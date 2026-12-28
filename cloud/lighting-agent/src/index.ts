import { getAgentByName } from "agents";
import { Buffer } from "node:buffer";
import jpeg from "jpeg-js";
import { z } from "zod";
import { access } from "./access.ts";
import { ConversationIndex, LightingConversation } from "./conversation.ts";
import { RemoteLightingChat, type RemoteChatAuth } from "./remote_chat.ts";
import type { ProviderConfiguration } from "./provider.ts";
import {
  documentProposalSchema,
  Failure,
  id,
  infer,
  turnSchema,
} from "./planner.ts";
import { controlCatalog, expandSurface, proposeSchema } from "./surface.ts";
import { temporaryOperation } from "./structured_reply.ts";

export { ConversationIndex, LightingConversation, RemoteLightingChat };
export interface Env extends ProviderConfiguration {
  CONVERSATIONS: DurableObjectNamespace<LightingConversation>;
  RESIDENT_INDEX: DurableObjectNamespace<ConversationIndex>;
  REMOTE_CONVERSATIONS?: DurableObjectNamespace<RemoteLightingChat>;
  REMOTE_MCP_CHAT?: string;
  CHAT_CREDENTIAL_KEY?: string;
  WORKER_LOADER?: WorkerLoader;
  SUPABASE_URL: string;
  SUPABASE_PUBLISHABLE_KEY: string;
  ACCEPT_NEW_TURNS: string;
  PILOT_PERCENT?: string;
  PILOT_RESIDENTS?: string;
  ENGINE_BACKLOG?: AnalyticsEngineDataset;
}
const json = (value: unknown, status = 200) =>
  Response.json(value, {
    status,
    headers: {
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    },
  });
const maxTurnBytes = 512 * 1024;
const maxPhotoBytes = 1_600_000;
async function bounded(req: Request, max: number) {
  if (Number(req.headers.get("content-length")) > max || !req.body)
    throw new Failure(413, "invalid_size");
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let count = 0;
  try {
    for (;;) {
      const item = await reader.read();
      if (item.done) break;
      count += item.value.length;
      if (count > max) {
        await reader.cancel();
        throw new Failure(413, "invalid_size");
      }
      chunks.push(item.value);
    }
  } finally {
    reader.releaseLock();
  }
  return Buffer.concat(chunks, count);
}
export function normalizedPhoto(raw: Uint8Array): string {
  if (raw.length < 4 || raw[0] !== 255 || raw[1] !== 216)
    throw new Failure(400, "invalid_photo");
  try {
    const pixels = jpeg.decode(raw, {
      useTArray: true,
      maxResolutionInMP: 2,
      maxMemoryUsageInMB: 64,
      tolerantDecoding: false,
    });
    if (pixels.width > 1600 || pixels.height > 1600) throw new Error();
    return Buffer.from(
      jpeg.encode(
        { width: pixels.width, height: pixels.height, data: pixels.data },
        80,
      ).data,
    ).toString("base64");
  } catch {
    throw new Failure(400, "invalid_photo");
  }
}
type RequestTrace = {
  event: "lighting_chat_request";
  route: string;
  turn: string;
  account?: string;
  conversation?: string;
  plan_id?: string;
  step?: number;
  step_outcome?: string;
  voice_decision?: "missing_setting" | "select_home" | "select_room" | "clarify_room" | "plan" | "answer";
  voice_rooms_with_controls?: number;
  room_count?: number;
  acknowledged_rooms?: number;
  observed_rooms?: number;
  duplicate?: boolean;
};

const turnRequest = z.strictObject({ id, text: z.string().trim().max(4000) });
const connectRequest = z.strictObject({
  credential_id: z.string().regex(/^[a-zA-Z0-9_-]{1,120}$/),
  token: z.string().regex(/^rhythm_agent_lighting_chat_[0-9a-f]{64}$/),
});
const stepOutcomes = new Set([
  "acknowledged", "observed", "verified", "awaiting_owner", "uncertain",
  "rejected", "walk_started", "partial", "queued",
]);
const remoteEnabled = (env: Env) =>
  env.REMOTE_MCP_CHAT === "true" &&
  Boolean(env.REMOTE_CONVERSATIONS) &&
  Buffer.from(env.CHAT_CREDENTIAL_KEY ?? "", "base64").length === 32;

async function turnPayload(req: Request, op: string, remote: boolean, trace: RequestTrace) {
  function decode(raw: string): unknown {
    const payload: unknown = JSON.parse(raw);
    if (payload && typeof payload === "object") {
      const field = remote || op === "propose" ? "id" : "turn";
      const turn = id.safeParse((payload as Record<string, unknown>)[field]);
      if (turn.success) trace.turn = turn.data;
    }
    return payload;
  }
  if (op === "photo") {
    if (!req.headers.get("content-type")?.startsWith("multipart/form-data;"))
      throw new Failure(415, "invalid_content_type");
    const bytes = await bounded(req, maxPhotoBytes + maxTurnBytes + 4096);
    const form = await new Response(bytes, {
      headers: { "content-type": req.headers.get("content-type")! },
    }).formData();
    const meta = form.get("turn"), image = form.get("photo");
    if (typeof meta !== "string" || !image || typeof image === "string" ||
        image.type !== "image/jpeg")
      throw new Failure(400, "invalid_photo");
    if (Buffer.byteLength(meta) > maxTurnBytes || image.size > maxPhotoBytes)
      throw new Failure(413, "invalid_size");
    return {
      payload: decode(meta),
      photo: normalizedPhoto(new Uint8Array(await image.arrayBuffer())),
    };
  }
  if (!req.headers.get("content-type")?.startsWith("application/json"))
    throw new Failure(415, "invalid_content_type");
  const limit = op === "turn" && !remote ? maxTurnBytes : op === "propose" ? 96_000 : 24_000;
  return {
    payload: decode((await bounded(req, limit)).toString("utf8")),
    photo: undefined,
  };
}

async function routeRemote(
  req: Request,
  env: Env,
  auth: RemoteChatAuth,
  name: string,
  op: string,
  trace: RequestTrace,
) {
  const agent = await getAgentByName(env.REMOTE_CONVERSATIONS!, name);
  if (op === "open" || op === "status" || op === "clear") {
    const result = op === "clear"
      ? await agent.clear(auth)
      : await agent.snapshot(auth, op === "status");
    return json(result.data, result.code);
  }
  const { payload, photo } = await turnPayload(req, op, true, trace);
  if (op === "connect") {
    const result = await agent.enroll(auth, connectRequest.parse(payload));
    return json(result.data, result.code);
  }
  const turn = turnRequest.parse(payload);
  trace.turn = turn.id;
  if (!turn.text && !photo) throw new Failure(400, "message_required");
  const result = await agent.submit(auth, { ...turn, photo });
  if ("duplicate" in result.data && result.data.duplicate === true) trace.duplicate = true;
  return json(result.data, result.code);
}

async function route(req: Request, env: Env, trace: RequestTrace | undefined) {
  const path = new URL(req.url).pathname;
  if (path === new URL(controlCatalog.$id).pathname && req.method === "GET")
    return Response.json(controlCatalog, {
      headers: { "cache-control": "public, max-age=300" },
    });
  if (path === "/health" && req.method === "GET")
    return json({ service: "lighting-agent", protocol: remoteEnabled(env) ? 3 : 2 });
  const op = path.split("/")[2];
  const v2 = path.startsWith("/v2/");
  const v3 = path.startsWith("/v3/");
  const inference = op === "open" || op === "turn" || op === "photo";
  // A phone-built proposal needs no inference but exists only on v2.
  if (!trace || (v3
    ? !["open", "status", "clear", "connect", "turn", "photo"].includes(op)
    : v2 ? !inference && op !== "propose" : op === "propose" || op === "connect"))
    return json({}, 404);
  if (req.method !== "POST") return json({}, 405);
  const bearer = req.headers.get("authorization") ?? "";
  if (!/^Bearer [^\s]+$/i.test(bearer)) return json({}, 401);
  const home = req.headers.get("x-rhythm-home") ?? "",
    instance = req.headers.get("x-rhythm-installation") ?? "";
  if (
    op !== "forget" &&
    (!id.safeParse(home).success || !instance.length || instance.length > 160)
  )
    return json({}, 400);
  const auth = await access(
    env,
    bearer,
    home,
    instance,
    op === "forget" ? "identity" : v3 ? "agent_check" : "check",
  );
  trace.account = auth.actor;
  const index = env.RESIDENT_INDEX.getByName(auth.actor);
  if (op === "forget") {
    await index.forget();
    return json({ queued: true });
  }
  if (!auth.hub) return json({}, 403);
  const enabled =
    (env.PILOT_RESIDENTS ?? "").split(",").includes(auth.actor) ||
    (parseInt(auth.actor.slice(0, 4), 16) / 65536) * 100 <
      Number(env.PILOT_PERCENT ?? 0);
  if (!enabled && !["clear", "status", "receipt", "cancel"].includes(op))
    return json({ error: "legacy_chat" }, 403);
  // Older phones disclose Workers AI and already route this response to the
  // OpenAI room chat. Existing sessions can still reconcile hub receipts.
  if (inference) {
    if (!v2 && !v3) return json({ error: "legacy_chat" }, 403);
    if (!env.OPENAI_API_KEY?.trim())
      return json({ error: "inference_unavailable" }, 503);
  }
  if (
    env.ACCEPT_NEW_TURNS !== "true" &&
    ["turn", "photo", "propose", "claim"].includes(op)
  )
    return json({ error: "pilot_paused" }, 503);
  const name = Buffer.from(
    await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode(
        JSON.stringify([auth.actor, auth.hub, instance]),
      ),
    ),
  ).toString("hex");
  trace.conversation = name;
  if (v3) {
    if (!env.REMOTE_CONVERSATIONS || (!remoteEnabled(env) && op !== "clear"))
      return json({ error: "remote_chat_unavailable" }, 404);
    if (!(await index.register("v3:" + name))) return json({}, 410);
    return routeRemote(req, env, {
      bearer,
      actor: auth.actor,
      home,
      hub: auth.hub,
      instance,
      mcp_url: auth.mcp_url ?? null,
    }, name, op, trace);
  }
  if (!(await index.register(name))) return json({}, 410);
  const agent = await getAgentByName(env.CONVERSATIONS, name);
  if (op === "open") {
    const reply = await agent.open();
    return json(
      reply.code === 200
        ? {
            ...reply.data,
            inference_provider: "openai",
            document_plans: true,
            full_configuration: true,
            outcome_controls: true,
            light_choices: true,
            whole_home_adjustments: true,
            timed_previews: true,
            scene_drafts: true,
            room_lookup: true,
            surfaces: true,
            ...(remoteEnabled(env) ? { remote_mcp_chat: true } : {}),
          }
        : reply.data,
      reply.code,
    );
  }
  const session = req.headers.get("x-rhythm-session") ?? "";
  if (!id.safeParse(session).success) return json({}, 400);
  const { payload, photo } = await turnPayload(req, op, false, trace);
  if (op === "propose") {
    // The phone built this step from a surface it validated. No inference or
    // quota; it becomes the durable plan exactly as a model step would.
    const proposal = z
      .union([proposeSchema, documentProposalSchema])
      .parse(payload);
    trace.turn = proposal.id;
    const admission = await agent.control(session, "begin", {
      turn: proposal.id,
    });
    if (admission.code !== 200) return json(admission.data, admission.code);
    try {
      const reply = await agent.finish(
        session,
        proposal.id,
        [proposal.step],
        false,
      );
      trace.plan_id = reply.data.plan?.id;
      return json(
        reply.code === 200 ? { ...reply.data, proposed: true } : reply.data,
        reply.code,
      );
    } catch (error) {
      await agent.control(session, "abort", { turn: proposal.id });
      throw error;
    }
  }
  if (op !== "turn" && op !== "photo") {
    const body = z.record(z.string(), z.unknown()).parse(payload);
    const plan = id.safeParse(body.plan);
    if (plan.success) trace.plan_id = plan.data;
    if (typeof body.index === "number" && Number.isSafeInteger(body.index))
      trace.step = body.index;
    const reply = await agent.control(session, op, body);
    if (reply.code === 200) {
      if (Array.isArray(body.batch) && ["prepare", "claim", "receipt"].includes(op)) {
        trace.room_count = body.batch.length;
        if (op === "receipt") {
          const plan = [reply.data.plan, ...(reply.data.history ?? [])]
            .find((item) => item?.id === body.plan);
          const steps = plan?.steps ?? [];
          trace.acknowledged_rooms = steps.filter((s) => s.status === "acknowledged").length;
          trace.observed_rooms = steps.filter((s) => s.status === "observed").length;
        }
      }
      if (op === "prepare") trace.step_outcome = "prepared";
      if (op === "claim") trace.step_outcome = "claimed";
      if (op === "cancel") trace.step_outcome = "cancelled";
      if (op === "receipt" && typeof body.outcome === "string" && stepOutcomes.has(body.outcome))
        trace.step_outcome = body.outcome;
    }
    return json(reply.data, reply.code);
  }
  const turn = turnSchema.parse(payload);
  trace.turn = turn.turn;
  if (
    turn.messages.at(-1)?.role !== "user" ||
    (!photo && !turn.messages.at(-1)?.text.trim())
  )
    return json({}, 400);
  const admission = await agent.control(session, "begin", { turn: turn.turn });
  if (admission.code !== 200) return json(admission.data, admission.code);
  try {
    await access(env, bearer, home, instance, "reserve");
    const decision = await infer(
      env, turn, photo, fetch,
      () => access(env, bearer, home, instance, "reserve"),
      { turn: turn.turn, account: auth.actor, conversation: name, route: trace.route },
    );
    // A successful HTTP response can be a lookup or a no-op. Keep speech,
    // room references and model text out of request logs.
    if (turn.voice_request) {
      trace.voice_decision = decision.missing_setting ? "missing_setting"
        : decision.select_home ? "select_home"
        : decision.room_query === "" ? "clarify_room"
        : decision.room_query ? "select_room"
        : decision.steps.length ? "plan" : "answer";
      trace.voice_rooms_with_controls = turn.targets.filter((t) =>
        t.included && t.ref.startsWith("r_") && t.tools.some(temporaryOperation)).length;
    }
    await access(env, bearer, home, instance, "check");
    const reply = await agent.finish(
      session,
      turn.turn,
      decision.steps,
      Boolean(photo),
      turn.voice_request === true && turn.timed_previews === undefined,
    );
    trace.plan_id = reply.data.plan?.id;
    if (reply.code === 200 && decision.unsupported)
      env.ENGINE_BACKLOG?.writeDataPoint({
        blobs: [decision.unsupported],
        doubles: [1],
      });
    return json(
      {
        ...reply.data,
        ...(reply.code === 200
          ? {
              text: decision.text,
              proposed: decision.steps.length > 0,
              room_query: decision.room_query,
              select_home: decision.select_home,
              ...(decision.outcome ? { outcome: decision.outcome } : {}),
              ...(decision.surface
                ? { a2ui: expandSurface(decision.surface, turn.turn) }
                : {}),
            }
          : {}),
      },
      reply.code,
    );
  } catch (error) {
    await agent.control(session, "abort", { turn: turn.turn });
    if (error instanceof Failure) throw error;
    if (error instanceof z.ZodError) throw new Failure(502, "invalid_proposal");
    throw new Failure(503, "inference_unavailable");
  }
}
export default {
  async fetch(req: Request, env: Env) {
    const started = performance.now();
    const endpoint = /^\/v[123]\/(open|status|turn|photo|propose|prepare|claim|receipt|cancel|connect|clear|forget)$/
      .exec(new URL(req.url).pathname);
    const suppliedTurn = id.safeParse(req.headers.get("x-rhythm-turn"));
    const trace: RequestTrace | undefined = endpoint ? {
      event: "lighting_chat_request",
      route: endpoint[0].slice(1),
      turn: suppliedTurn.success ? suppliedTurn.data : crypto.randomUUID(),
    } : undefined;
    let response: Response;
    try {
      response = await route(req, env, trace);
    } catch (error) {
      if (error instanceof Failure)
        response = json({ error: error.message }, error.status);
      else if (error instanceof SyntaxError || error instanceof z.ZodError)
        response = json({ error: "invalid_request" }, 400);
      else response = json({ error: "service_unavailable" }, 503);
    }
    if (trace) {
      const reason = response.ok ? undefined :
        await response.clone().json<{ error?: string; reason?: string }>();
      const headers = new Headers(response.headers);
      headers.set("x-rhythm-turn", trace.turn);
      // The Durable Object records one terminal event for each accepted v3 turn.
      const queuedTurn = response.status === 202 &&
        (trace.route === "v3/turn" || trace.route === "v3/photo");
      if (!queuedTurn) {
        console.log({
          ...trace,
          worker_version: env.CF_VERSION_METADATA?.id ?? "local",
          status: response.status,
          latency_ms: Math.round(performance.now() - started),
          outcome: trace.duplicate ? "duplicate" : response.ok ? "succeeded" : "rejected",
          error: reason?.error ?? reason?.reason ?? (response.ok ? undefined : "http_" + response.status),
        });
      }
      return new Response(response.body, { status: response.status, headers });
    }
    return response;
  },
} satisfies ExportedHandler<Env>;
