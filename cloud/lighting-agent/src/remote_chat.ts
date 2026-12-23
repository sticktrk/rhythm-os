import { createOpenAI } from "@ai-sdk/openai";
import {
  AIChatAgent,
  type ChatResponseResult,
  type OnChatMessageOptions,
} from "@cloudflare/ai-chat";
import { DynamicWorkerExecutor } from "@cloudflare/codemode";
import { aiTools, createCodeTool } from "@cloudflare/codemode/ai";
import {
  convertToModelMessages,
  jsonSchema,
  stepCountIs,
  streamText,
  tool,
  type ToolSet,
  type UIMessage,
} from "ai";
import { Buffer } from "node:buffer";
import { z } from "zod";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";
import { access } from "./access.ts";
import type { Env } from "./index.ts";
import { Failure } from "./planner.ts";
import { openAIConfiguration } from "./provider.ts";
import { remoteChatSystem } from "./remote_chat_prompt.ts";

export type RemoteChatAuth = {
  bearer: string;
  actor: string;
  home: string;
  hub: string;
  instance: string;
  mcp_url: string | null;
};

type Credential = { id: string; secret: string; url: string };
type Turn = {
  id: string;
  run: string;
  requestId?: string;
  auth: Omit<RemoteChatAuth, "bearer">;
  bearer: string;
  credentialId: string;
  deadline: number;
  route: "v3/turn" | "v3/photo";
  calls: number;
  error?: string;
};
type Pending = { id: string; turn: string; expires_at_epoch_ms?: number };
type State = {
  credential?: Credential;
  turn?: Turn;
  pending: Pending[];
  seen: string[];
  error?: string;
};
const stateKey = "rhythm_remote_chat";
const activityKey = "rhythm_remote_chat_activity";
const deletedAccountKey = "rhythm_remote_chat_account_deleted";
const idleMs = 7 * 24 * 60 * 60 * 1000;
const deadlineMs = 80_000;
const modelCallLimit = 8;
const hubRequestMs = 8_000;

const surface = z.object({
  title: z.string().trim().min(1).max(100),
  body: z.string().trim().max(500).optional(),
  items: z.array(z.string().trim().min(1).max(140)).max(6),
  selectable: z.boolean().optional(),
}).refine(({ selectable, items }) =>
  !selectable || (items.length > 0 &&
    new Set(items.map((name) => name.toLowerCase())).size === items.length)
);
const outcome = z.object({
  plan_id: z.string().min(1).max(160),
  expires_at_epoch_ms: z.number().optional(),
  status: z.string().regex(/^[a-z_]{1,60}$/),
});
const toolContent = z.object({
  isError: z.boolean().optional(),
  content: z.array(z.object({ type: z.string(), text: z.string().optional() })),
});

const errorText: Record<string, string> = {
  account_unavailable: "Your access to this hub could not be verified.",
  credential_required: "Reconnect Assistant access to continue this chat.",
  hub_unavailable:
    "I lost contact with the hub. Check its connection and review any plans already sent for approval.",
  inference_unavailable:
    "I couldn't finish this lighting request. Check any plans already sent for approval.",
  remote_mcp_unavailable:
    "Turn on Remote access and Remote MCP for this hub to use chat.",
  turn_timeout:
    "This request ran out of time. Check any plans already sent for approval.",
  turn_limit:
    "I reached the limit for this request. Try breaking it into smaller changes.",
};
const outcomeText: Record<string, string> = {
  applied: "The owner approved the change and the hub reported it applied.",
  queued: "The owner approved the change and the hub queued it.",
  acknowledged: "The owner approved the change and the hub acknowledged it.",
  verified: "The owner approved the change and the hub verified it.",
  unverified:
    "The owner approved the change. The hub could not verify the result.",
  declined: "The owner declined the change.",
  expired: "The hub reports this review expired.",
  partial:
    "The owner approved the change and the hub reported a partial result.",
  failed: "The owner approved the change and the hub reported it failed.",
  rejected: "The owner approved the review and the hub rejected the change.",
};

type PublicState = {
  messages: {
    id: string;
    role: "user" | "assistant";
    text: string;
    photo?: boolean;
    surfaces?: z.infer<typeof surface>[];
  }[];
  running: boolean;
  credential_id?: string;
  remote_available: boolean;
  error?: string;
  pending: { id: string; expires_at_epoch_ms?: number }[];
  duplicate?: boolean;
};
const reply = (code: number, data: PublicState | { error: string }) => ({
  code,
  data,
});
const failureCode = (error: unknown, fallback: string) =>
  error instanceof Failure ? error.message : fallback;

function mcpUrl(value: string | null) {
  if (!value) throw new Failure(409, "remote_mcp_unavailable");
  const url = new URL(value);
  if (
    url.protocol !== "https:" || url.pathname !== "/api/assistant/mcp" ||
    url.username || url.password || url.port || url.search || url.hash
  ) throw new Failure(409, "remote_mcp_unavailable");
  return url;
}

function readOutcome(raw: unknown) {
  const envelope = toolContent.safeParse(raw);
  if (!envelope.success || envelope.data.isError) return;
  for (const part of envelope.data.content) {
    if (part.type !== "text" || !part.text) continue;
    try {
      const parsed = outcome.safeParse(JSON.parse(part.text));
      if (parsed.success) return parsed.data;
    } catch {
      // MCP text content need not be JSON.
    }
  }
}

function messageText(message: UIMessage) {
  return message.parts.flatMap((part) =>
    part.type === "text" ? [part.text] : []
  ).join("\n");
}

export class RemoteLightingChat
  extends AIChatAgent<Env, unknown, Record<never, never>> {
  maxPersistedMessages = 80;
  #connections = new Set<string>();
  #finishing?: string;
  #clearing?: Promise<void>;
  #generation = 0;
  #writes = new Set<Promise<void>>();
  #turnConnections = new Map<string, () => Promise<void>>();
  #refreshing?: Promise<void>;

  #state(): State {
    return this.ctx.storage.kv.get<State>(stateKey) ??
      { pending: [], seen: [] };
  }

  #save(state: State) {
    this.ctx.storage.kv.put(stateKey, state);
  }

  async #key() {
    const bytes = Buffer.from(this.env.CHAT_CREDENTIAL_KEY ?? "", "base64");
    if (bytes.length !== 32) throw new Failure(503, "service_unavailable");
    return crypto.subtle.importKey(
      "raw",
      new Uint8Array(bytes),
      { name: "AES-GCM" },
      false,
      ["encrypt", "decrypt"],
    );
  }

  async #seal(secret: string, purpose: string) {
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const body = await crypto.subtle.encrypt(
      {
        name: "AES-GCM",
        iv,
        additionalData: new TextEncoder().encode(`${this.name}:${purpose}`),
      },
      await this.#key(),
      new TextEncoder().encode(secret),
    );
    return Buffer.concat([iv, new Uint8Array(body)]).toString("base64");
  }

  async #unseal(secret: string, purpose: string) {
    const data = new Uint8Array(Buffer.from(secret, "base64"));
    const body = await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: data.subarray(0, 12),
        additionalData: new TextEncoder().encode(`${this.name}:${purpose}`),
      },
      await this.#key(),
      data.subarray(12),
    );
    return new TextDecoder().decode(body);
  }

  #publicState(auth: RemoteChatAuth): PublicState {
    const { credential, pending, turn, error } = this.#state();
    const messages = this.messages.flatMap((message) => {
      const text = messageText(message);
      const photo = message.parts.some((part) => part.type === "file");
      const surfaces = message.parts.flatMap((part) => {
        if (
          part.type !== "tool-show_lighting_card" ||
          part.state !== "output-available"
        ) return [];
        const parsed = surface.safeParse(part.output);
        return parsed.success ? [parsed.data] : [];
      }).slice(0, 3);
      if (!text && !photo && !surfaces.length) return [];
      return [{
        id: message.id,
        role: message.role === "system" ? "assistant" : message.role,
        text,
        ...(photo ? { photo: true } : {}),
        ...(surfaces.length ? { surfaces } : {}),
      }];
    });
    return {
      messages,
      running: !!turn,
      credential_id: credential?.id,
      remote_available: !!auth.mcp_url,
      error,
      pending: pending.map(({ id, expires_at_epoch_ms }) => ({
        id,
        expires_at_epoch_ms,
      })),
    };
  }

  #persist(messages: UIMessage[]) {
    const write = this.persistMessages(messages);
    this.#writes.add(write);
    return write.finally(() => this.#writes.delete(write));
  }

  async #touch() {
    if (this.#clearing) return;
    const activity = this.ctx.storage.kv.get<number>(activityKey);
    const now = Date.now();
    this.ctx.storage.kv.put(activityKey, now);
    if (!activity) {
      await this.schedule(new Date(now + idleMs), "expireIdleChat", undefined, {
        idempotent: true,
      });
    }
  }

  async expireIdleChat() {
    const activity = this.ctx.storage.kv.get<number>(activityKey);
    if (!activity) return;
    const expiry = activity + idleMs;
    if (expiry <= Date.now()) await this.erase();
    else await this.schedule(new Date(expiry), "expireIdleChat");
  }

  async snapshot(auth: RemoteChatAuth, refresh = false) {
    if (this.ctx.storage.kv.get(deletedAccountKey)) {
      return reply(410, { error: "account_unavailable" });
    }
    await this.#expireOverdue();
    const state = this.#state();
    if (state.credential || state.seen.length) await this.#touch();
    if (refresh && !this.#state().turn && !this.#clearing) {
      await this.#refresh(auth);
    }
    return reply(200, this.#publicState(auth));
  }

  async enroll(
    auth: RemoteChatAuth,
    input: { credential_id: string; token: string },
  ) {
    if (this.ctx.storage.kv.get(deletedAccountKey)) {
      return reply(410, { error: "account_unavailable" });
    }
    if (this.#state().turn || this.#clearing) {
      return reply(409, { error: "turn_in_progress" });
    }
    const generation = this.#generation;
    if (!/^rhythm_agent_lighting_chat_[0-9a-f]{64}$/.test(input.token)) {
      return reply(400, { error: "invalid_credential" });
    }
    const id = Buffer.from(
      await crypto.subtle.digest(
        "SHA-256",
        new TextEncoder().encode(input.token),
      ),
    )
      .toString("hex").slice(0, 16);
    if (id !== input.credential_id) {
      return reply(400, { error: "invalid_credential" });
    }
    if (this.ctx.storage.kv.get("revoke:" + id)) {
      return reply(409, { error: "credential_required" });
    }
    if (!auth.mcp_url) return reply(409, { error: "remote_mcp_unavailable" });
    const url = mcpUrl(auth.mcp_url);
    const before = this.#state().credential;
    try {
      const verified = await this.#openHub(
        auth,
        input.token,
        AbortSignal.timeout(hubRequestMs),
      );
      await verified.close();
    } catch (error) {
      return reply(error instanceof Failure ? error.status : 503, {
        error: failureCode(error, "hub_unavailable"),
      });
    }
    const secret = await this.#seal(input.token, "credential:" + id);
    const state = this.#state();
    const credential = { id, secret, url: url.href };
    if (
      generation !== this.#generation || state.turn || this.#clearing ||
      state.credential?.id !== before?.id
    ) {
      if (state.credential?.id !== id) await this.#retire(credential);
      return reply(409, { error: "turn_in_progress" });
    }
    state.credential = credential;
    state.error = undefined;
    if (before && before.id !== id) state.pending = [];
    this.#save(state);
    const retired = before && before.id !== id
      ? this.#retire(before)
      : undefined;
    await this.#touch();
    await retired;
    return reply(200, this.#publicState(auth));
  }

  async submit(
    auth: RemoteChatAuth,
    input: { id: string; text: string; photo?: string },
  ) {
    await this.#refreshing;
    await this.#expireOverdue();
    if (!auth.mcp_url) return reply(409, { error: "remote_mcp_unavailable" });
    const url = mcpUrl(auth.mcp_url);
    const { bearer, ...scope } = auth;
    const sealed = await this.#seal(bearer, "turn:" + input.id);
    if (this.ctx.storage.kv.get(deletedAccountKey)) {
      return reply(410, { error: "account_unavailable" });
    }
    const state = this.#state();
    if (state.seen.includes(input.id) || state.turn?.id === input.id) {
      return reply(200, { ...this.#publicState(auth), duplicate: true });
    }
    if (state.turn || this.#clearing) {
      return reply(409, { error: "turn_in_progress" });
    }
    if (state.credential?.url !== url.href) {
      return reply(409, { error: "credential_required" });
    }
    const turn: Turn = {
      id: input.id,
      run: crypto.randomUUID(),
      auth: scope,
      bearer: sealed,
      deadline: Date.now() + deadlineMs,
      credentialId: state.credential.id,
      route: input.photo ? "v3/photo" : "v3/turn",
      calls: 0,
    };
    state.turn = turn;
    state.error = undefined;
    this.#save(state);
    try {
      await this.schedule(
        new Date(turn.deadline),
        "expireRemoteTurn",
        turn.run,
      );
      await this.#authorize(auth, "agent_reserve");
      if (this.#state().turn?.run !== turn.run) {
        return reply(409, { error: "turn_cleared" });
      }
      const parts: UIMessage["parts"] = [];
      if (input.text) parts.push({ type: "text", text: input.text });
      if (input.photo) {
        parts.push({
          type: "file",
          mediaType: "image/jpeg",
          url: "data:image/jpeg;base64," + input.photo,
        });
      }
      await this.#persist([...this.messages, {
        id: input.id,
        role: "user",
        parts,
      }]);
      const current = this.#state();
      if (current.turn?.run !== turn.run) {
        return reply(409, { error: "turn_cleared" });
      }
      current.seen = [...current.seen.slice(-255), input.id];
      this.#save(current);
      await this.#touch();
      await this.schedule(0, "runRemoteTurn", turn.run);
      return reply(202, this.#publicState(auth));
    } catch (error) {
      const code = failureCode(error, "inference_unavailable");
      await this.#finish(turn.run, code, false);
      return reply(error instanceof Failure ? error.status : 503, {
        error: code,
      });
    }
  }

  async runRemoteTurn(run: string) {
    if (this.#state().turn?.run !== run) return;
    try {
      const result = await this.saveMessages((messages) => [...messages]);
      await this.#finish(
        run,
        result.status === "completed" ? undefined : "inference_unavailable",
      );
    } catch {
      await this.#finish(run, "inference_unavailable");
    }
  }

  async #expireOverdue() {
    const { turn } = this.#state();
    if (turn && turn.deadline <= Date.now()) {
      await this.expireRemoteTurn(turn.run);
    }
  }

  async expireRemoteTurn(run: string) {
    if (this.#state().turn?.run !== run) return;
    this.resetTurnState();
    await this.#finish(run, "turn_timeout");
  }

  async #finish(run: string, fallback?: string, show = true) {
    const state = this.#state();
    const turn = state.turn;
    if (
      !turn || turn.run !== run || this.#finishing === run || this.#clearing
    ) return;
    this.#finishing = run;
    try {
      const error = turn.error ?? fallback;
      if (error && show) {
        const id = `turn-status-${turn.id}`;
        await this.#persist([
          ...this.messages.filter((message) => message.id !== id),
          {
            id,
            role: "assistant",
            parts: [{
              type: "text",
              text: errorText[error] ?? errorText.inference_unavailable,
            }],
          },
        ]);
      }
      const current = this.#state();
      if (current.turn?.run !== run) return;
      current.turn = undefined;
      current.error = error;
      if (error === "credential_required") {
        current.credential = undefined;
        current.pending = [];
      }
      this.#save(current);
      this.#logTurn(
        turn,
        current.pending,
        error ? "error" : "completed",
        error,
      );
    } finally {
      await this.#turnConnections.get(run)?.();
      this.#turnConnections.delete(run);
      if (this.#finishing === run) this.#finishing = undefined;
    }
  }

  #logTurn(
    turn: Turn,
    pending: Pending[],
    outcome: "error" | "completed" | "cancelled",
    error?: string,
  ) {
    console.log({
      event: "lighting_chat_turn",
      turn: turn.id,
      account: turn.auth.actor,
      conversation: this.name,
      route: turn.route,
      latency_ms: Date.now() - (turn.deadline - deadlineMs),
      worker_version: this.env.CF_VERSION_METADATA?.id ?? "local",
      outcome,
      error,
      plan_id: pending.find((item) => item.turn === turn.id)?.id,
    });
  }

  async clear(auth: RemoteChatAuth) {
    if (this.ctx.storage.kv.get(deletedAccountKey)) {
      return reply(410, { error: "account_unavailable" });
    }
    await this.erase();
    return reply(200, this.#publicState(auth));
  }

  async eraseAccount() {
    this.ctx.storage.kv.put(deletedAccountKey, true);
    await this.erase();
  }

  async erase() {
    if (!this.#clearing) {
      ++this.#generation;
      this.#clearing = this.#erase().finally(() => {
        this.#clearing = undefined;
      });
    }
    await this.#clearing;
  }

  async #erase() {
    const { credential, turn, pending } = this.#state();
    this.resetTurnState();
    this.ctx.storage.kv.delete(stateKey);
    this.ctx.storage.kv.delete(activityKey);
    if (turn) this.#logTurn(turn, pending, "cancelled");
    const retired = credential ? this.#retire(credential) : undefined;
    try {
      await Promise.allSettled(this.#writes);
      await this.sessions.session().clearMessages();
      this._resumableStream.clearAll();
    } finally {
      await retired;
    }
  }

  // A clear removes local authority immediately. An offline hub receives its
  // own revocation request once reachable; only this callback can use the key.
  async #retire(credential: Credential) {
    this.ctx.storage.kv.put("revoke:" + credential.id, credential);
    await this.schedule(60, "retryRevocations", undefined, {
      idempotent: true,
    });
    if (await this.#revoke(credential)) {
      this.ctx.storage.kv.delete("revoke:" + credential.id);
    }
  }

  async retryRevocations() {
    const pending = this.ctx.storage.kv.list<Credential>({ prefix: "revoke:" });
    for (const [key, credential] of pending) {
      if (await this.#revoke(credential)) this.ctx.storage.kv.delete(key);
    }
    if (
      Array.from(this.ctx.storage.kv.list({ prefix: "revoke:", limit: 1 }))
        .length
    ) {
      await this.schedule(3600, "retryRevocations");
    }
  }

  async #revoke(credential: Credential) {
    try {
      const url = mcpUrl(credential.url);
      const response = await fetch(
        new URL("/api/auth/lighting-chat-token", url),
        {
          method: "DELETE",
          redirect: "manual",
          headers: {
            authorization: "Bearer " +
              await this.#unseal(
                credential.secret,
                "credential:" + credential.id,
              ),
          },
          signal: AbortSignal.timeout(hubRequestMs),
        },
      );
      return response.ok || response.status === 401;
    } catch {
      return false;
    }
  }

  async #authorize(
    auth: RemoteChatAuth,
    action: "agent_check" | "agent_reserve",
  ) {
    const live = await access(
      this.env,
      auth.bearer,
      auth.home,
      auth.instance,
      action,
    );
    if (live.actor !== auth.actor || live.hub !== auth.hub) {
      throw new Failure(403, "account_unavailable");
    }
    if (live.mcp_url !== auth.mcp_url) {
      throw new Failure(409, "remote_mcp_unavailable");
    }
  }

  async #openHub(
    auth: RemoteChatAuth,
    token: string,
    signal: AbortSignal,
    turn?: Turn,
  ) {
    const url = mcpUrl(auth.mcp_url);
    const serverId = "hub_" + crypto.randomUUID().replaceAll("-", "");
    this.#connections.add(serverId);
    let closed = false;
    const close = async () => {
      if (closed) return;
      closed = true;
      this.#connections.delete(serverId);
      await this.mcp.removeServer(serverId);
    };
    let contactFailure: Failure | undefined;
    try {
      for (const { id } of this.mcp.listServers()) {
        if (!this.#connections.has(id)) await this.mcp.removeServer(id);
      }
      // Do not place bearer credentials in the SDK's persisted transport options.
      // The closure authorizes fresh membership and the exact destination before each request.
      await this.mcp.registerServer(serverId, {
        name: "Rhythm hub",
        url: url.href,
        client: { versionNegotiation: { mode: "legacy" } },
        transport: {
          type: "streamable-http",
          fetch: async (input, options) => {
            try {
              signal.throwIfAborted();
              if (closed || (turn && this.#state().turn?.run !== turn.run)) {
                throw new Failure(503, "hub_unavailable");
              }
              const request = new Request(input, options);
              if (request.url !== url.href) {
                throw new Failure(503, "hub_unavailable");
              }
              await this.#authorize(auth, "agent_check");
              if (closed || (turn && this.#state().turn?.run !== turn.run)) {
                throw new Failure(503, "hub_unavailable");
              }
              const headers = new Headers(request.headers);
              headers.set("authorization", "Bearer " + token);
              const response = await fetch(request, {
                headers,
                redirect: "manual",
                signal: AbortSignal.any([
                  signal,
                  request.signal,
                  AbortSignal.timeout(hubRequestMs),
                ]),
              });
              if (response.status === 401) {
                throw new Failure(403, "credential_required");
              }
              if (response.status === 403) {
                throw new Failure(409, "remote_mcp_unavailable");
              }
              if (response.status >= 300 && response.status !== 405) {
                throw new Failure(503, "hub_unavailable");
              }
              return response;
            } catch (error) {
              contactFailure = error instanceof Failure
                ? error
                : new Failure(503, "hub_unavailable");
              throw contactFailure;
            }
          },
        },
      });
      const connection = await this.mcp.connectToServer(serverId);
      if (connection.state !== "connected") {
        throw contactFailure ?? new Failure(503, "hub_unavailable");
      }
      const discovered = await this.mcp.discoverIfConnected(serverId, {
        timeoutMs: hubRequestMs,
      });
      if (!discovered?.success) {
        throw contactFailure ?? new Failure(503, "hub_unavailable");
      }
      return { serverId, close, failure: () => contactFailure };
    } catch (error) {
      await close();
      throw error;
    }
  }

  async #refresh(auth: RemoteChatAuth) {
    if (this.#refreshing) return this.#refreshing;
    if (!auth.mcp_url || !this.#state().pending.length) return;
    this.#refreshing = this.#readDecisions(auth).finally(() => {
      this.#refreshing = undefined;
    });
    return this.#refreshing;
  }

  async #readDecisions(auth: RemoteChatAuth) {
    const { credential, pending } = this.#state();
    const generation = this.#generation;
    if (!credential || credential.url !== auth.mcp_url) return;
    const signal = AbortSignal.timeout(hubRequestMs * 2);
    try {
      const token = await this.#unseal(
        credential.secret,
        "credential:" + credential.id,
      );
      const hub = await this.#openHub(auth, token, signal);
      try {
        const discovered = await Promise.allSettled(
          pending.map(async (item) => {
            const raw = await this.mcp.callTool({
              serverId: hub.serverId,
              name: "read_plan_outcome",
              arguments: { plan_id: item.id },
            }, { signal });
            const receipt = readOutcome(raw);
            if (
              !receipt || receipt.plan_id !== item.id ||
              ["reviewed", "awaiting_owner_approval", "applying"].includes(
                receipt.status,
              )
            ) return;
            const text = outcomeText[receipt.status] ??
              "The hub reported this review ended with status: " +
                receipt.status;
            const message: UIMessage = {
              id: "hub-receipt-" + item.id,
              role: "system",
              parts: [{ type: "text", text }],
            };
            return { item, receipt, message };
          }),
        );
        const receipts = discovered.flatMap((result) =>
          result.status === "fulfilled" && result.value ? [result.value] : []
        );
        if (
          !receipts.length || generation !== this.#generation ||
          this.#clearing || this.#state().credential?.id !== credential.id
        ) return;
        const messageIds = new Set(this.messages.map(({ id }) => id));
        await this.#persist([
          ...this.messages,
          ...receipts.filter(({ message }) => !messageIds.has(message.id)).map((
            { message },
          ) => message),
        ]);
        const state = this.#state();
        if (
          generation !== this.#generation || this.#clearing ||
          state.credential?.id !== credential.id
        ) return;
        const settled = new Set(receipts.map(({ item }) => item.id));
        state.pending = state.pending.filter((plan) => !settled.has(plan.id));
        this.#save(state);
        for (const { item, receipt } of receipts) {
          console.log({
            event: "lighting_chat_control",
            route: "v3/status",
            outcome: receipt.status,
            turn: item.turn,
            plan_id: item.id,
          });
        }
      } finally {
        await hub.close();
      }
    } catch {
      // Retain pending IDs when the hub can't confirm their outcome yet.
    }
  }

  #recordPlan(turn: Turn, raw: unknown) {
    const pending = readOutcome(raw);
    if (pending?.status !== "awaiting_owner_approval") return;
    const state = this.#state();
    if (
      state.turn?.run !== turn.run ||
      state.pending.some((item) => item.id === pending.plan_id)
    ) return;
    state.pending = [...state.pending, {
      id: pending.plan_id,
      turn: turn.id,
      expires_at_epoch_ms: pending.expires_at_epoch_ms,
    }];
    this.#save(state);
    console.log({
      event: "lighting_chat_control",
      route: turn.route,
      outcome: pending.status,
      turn: turn.id,
      plan_id: pending.plan_id,
    });
  }

  #setTurnError(run: string, error: string) {
    const state = this.#state();
    if (state.turn?.run !== run || state.turn.error) return;
    state.turn.error = error;
    this.#save(state);
  }

  override async onChatMessage(
    _onFinish: Parameters<AIChatAgent<Env>["onChatMessage"]>[0],
    options?: OnChatMessageOptions,
  ) {
    const state = this.#state();
    const { turn, credential } = state;
    if (!turn || !credential || turn.credentialId !== credential.id) return;
    turn.requestId = options?.requestId;
    this.#save(state);
    const signal = AbortSignal.any([
      AbortSignal.timeout(Math.max(1, turn.deadline - Date.now())),
      ...(options?.abortSignal ? [options.abortSignal] : []),
    ]);
    try {
      const auth = {
        ...turn.auth,
        bearer: await this.#unseal(turn.bearer, "turn:" + turn.id),
      };
      const token = await this.#unseal(
        credential.secret,
        "credential:" + credential.id,
      );
      await this.#refresh(auth);
      const hub = await this.#openHub(auth, token, signal, turn);
      this.#turnConnections.set(turn.run, hub.close);
      const resources = this.mcp.listResources({ serverId: hub.serverId });
      const lightingTools: ToolSet = {};
      for (const item of this.mcp.listTools({ serverId: hub.serverId })) {
        lightingTools[item.name] = tool({
          description: item.description,
          strict: false,
          inputSchema: jsonSchema<Record<string, unknown>>(
            item.inputSchema as Parameters<typeof jsonSchema>[0],
          ),
          execute: async (input) => {
            try {
              signal.throwIfAborted();
              const raw = await this.mcp.callTool({
                serverId: hub.serverId,
                name: item.name,
                arguments: input,
              }, { signal });
              this.#recordPlan(turn, raw);
              return raw;
            } catch (error) {
              this.#setTurnError(
                turn.run,
                signal.aborted
                  ? "turn_timeout"
                  : failureCode(hub.failure() ?? error, "hub_unavailable"),
              );
              throw new Error("The hub did not confirm this tool call.");
            }
          },
        });
      }
      const guidance: ToolSet = resources.length
        ? {
          read_hub_guidance: tool({
            description:
              "Read an advertised hub guidance resource. Available topics: " +
              resources.map((item) => `${item.name} (${item.uri})`).join(", "),
            inputSchema: z.object({ uri: z.string() }),
            execute: async ({ uri }) => {
              if (!resources.some((item) => item.uri === uri)) {
                return { error: "unknown_guidance" };
              }
              return this.mcp.readResource({ serverId: hub.serverId, uri }, {
                signal,
              });
            },
          }),
        }
        : {};
      const presentation = {
        show_lighting_card: tool({
          description:
            "Show a compact lighting summary. For room or light choices, set selectable to true and list up to six distinct display names as items. Tapping sends the selected name as a chat reply and cannot approve a change.",
          strict: false,
          inputSchema: surface,
          execute: async (card) => card,
        }),
      };
      const code: ToolSet = this.env.WORKER_LOADER
        ? {
          run_lighting_code: createCodeTool({
            tools: [aiTools(lightingTools)],
            executor: new DynamicWorkerExecutor({
              loader: this.env.WORKER_LOADER,
              globalOutbound: null,
              timeout: 8_000,
            }),
          }),
        }
        : {};
      const trace = {
        turn: turn.id,
        account: auth.actor,
        conversation: this.name,
        route: turn.route,
      };
      const { model, reasoning } = lightingModelSettings(
        this.env.RHYTHM_CHAT_MODEL,
      );
      const provider = createOpenAI({
        baseURL: openAIConfiguration(this.env).baseURL,
        apiKey: this.env.OPENAI_API_KEY,
        fetch: async (input, init) => {
          const state = this.#state();
          if (state.turn?.run !== turn.run || state.turn.error) {
            throw new Error("Turn ended.");
          }
          if (++state.turn.calls > modelCallLimit) {
            this.#setTurnError(turn.run, "turn_limit");
            throw new Error("Model call limit reached.");
          }
          this.#save(state);
          const request = new Request(input, init);
          const headers = new Headers(request.headers);
          const gateway = openAIConfiguration(this.env, {
            ...trace,
            call: state.turn.calls,
          });
          for (const [key, value] of Object.entries(gateway.headers)) {
            headers.set(key, value);
          }
          const response = await fetch(request, {
            headers,
            redirect: "manual",
          });
          if (response.status >= 300 && response.status < 400) {
            throw new Error(
              "The configured model endpoint redirected the request.",
            );
          }
          return response;
        },
      });
      const tools: ToolSet = {
        ...lightingTools,
        ...guidance,
        ...presentation,
        ...code,
      };
      const latestPhoto = [...this.messages].reverse().find((message) =>
        message.parts.some((part) => part.type === "file")
      );
      const messages = this.messages.map((message) =>
        message.id === latestPhoto?.id ? message : {
          ...message,
          parts: message.parts.map((part) =>
            part.type !== "file" ? part : {
              type: "text" as const,
              text: "[Photo shared earlier in this chat]",
            }
          ),
        }
      );
      const result = streamText({
        model: provider.responses(model),
        system: remoteChatSystem,
        messages: await convertToModelMessages(messages, { tools }),
        tools,
        allowSystemInMessages: true,
        stopWhen: stepCountIs(modelCallLimit),
        maxOutputTokens: 4096,
        maxRetries: 0,
        abortSignal: signal,
        providerOptions: {
          openai: {
            store: false,
            parallelToolCalls: false,
            ...(reasoning ? { reasoningEffort: reasoning.effort } : {}),
          },
        },
        onError: () =>
          this.#setTurnError(
            turn.run,
            signal.aborted ? "turn_timeout" : "inference_unavailable",
          ),
        onFinish: ({ finishReason }) => {
          if (
            finishReason === "tool-calls" &&
            !this.#state().pending.some(({ turn: id }) => id === turn.id)
          ) {
            this.#setTurnError(turn.run, "turn_limit");
          }
        },
        onAbort: () => this.#setTurnError(turn.run, "turn_timeout"),
      });
      return result.toUIMessageStreamResponse({
        onError: () => "The lighting turn could not complete.",
      });
    } catch (error) {
      this.#setTurnError(
        turn.run,
        signal.aborted
          ? "turn_timeout"
          : failureCode(error, "inference_unavailable"),
      );
      return undefined;
    }
  }

  protected override async onChatResponse(result: ChatResponseResult) {
    const turn = this.#state().turn;
    if (turn?.requestId === result.requestId) {
      await this.#finish(
        turn.run,
        result.status === "completed" ? undefined : "inference_unavailable",
      );
    }
  }
}
