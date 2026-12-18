import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { test } from "node:test";
import jpeg from "jpeg-js";
import { convertV4MiniflareOptions, Miniflare } from "miniflare";

const home = crypto.randomUUID(),
  actor = crypto.randomUUID(),
  hub = crypto.randomUUID();
const token = "rhythm_agent_lighting_chat_" + "a".repeat(64);
const credentialId = createHash("sha256").update(token).digest("hex").slice(
  0,
  16,
);
const gateway = "https://gateway.ai.cloudflare.com/v1/account/gateway/openai";
const endpoint = "https://fixture-hub.rhythm.lighting/api/assistant/mcp";
const room = "fixture-kitchen";
const guide = "rhythm://hub/assistant/guidance/scenes";
let planId = "fixture-review-1";
const cloudy = "It's cloudy out, adjust the home.";
const picker = {
  title: "Which kitchen light?",
  items: ["Island", "Sink", "Pantry"],
  selectable: true,
};
const schema = (properties: Record<string, unknown>) => ({
  type: "object",
  properties,
  required: Object.keys(properties),
  additionalProperties: false,
});
const tool = (name: string, properties: Record<string, unknown>) => ({
  name,
  description: name,
  inputSchema: schema(properties),
});
const string = { type: "string" };
const advertised = [
  tool("read_rooms", {}),
  tool("read_lighting_state", {}),
  tool("plan_home_scene", { room: string, palette: string }),
  tool("apply_home_scene", { plan_id: string, confirmed: { type: "boolean" } }),
  tool("read_plan_outcome", { plan_id: string }),
];

function modelResponse(value: string | { name: string; args: object }) {
  const id = "item_" + crypto.randomUUID();
  const events: object[] = [
    {
      type: "response.created",
      response: {
        id: "resp_" + crypto.randomUUID(),
        created_at: 1,
        model: "fixture",
      },
    },
  ];
  if (typeof value === "string") {
    const item = { type: "message", id, phase: "final_answer" };
    events.push(
      { type: "response.output_item.added", output_index: 0, item },
      { type: "response.output_text.delta", item_id: id, delta: value },
      { type: "response.output_item.done", output_index: 0, item },
    );
  } else {
    const item = {
      type: "function_call",
      id,
      call_id: "call_" + crypto.randomUUID(),
      name: value.name,
      arguments: JSON.stringify(value.args),
    };
    events.push(
      { type: "response.output_item.added", output_index: 0, item },
      {
        type: "response.function_call_arguments.delta",
        item_id: id,
        output_index: 0,
        delta: item.arguments,
      },
      {
        type: "response.output_item.done",
        output_index: 0,
        item: { ...item, status: "completed" },
      },
    );
  }
  events.push({
    type: "response.completed",
    response: {
      usage: { input_tokens: 100, output_tokens: 20, total_tokens: 120 },
    },
  });
  return new Response(
    events.map((event) => "data: " + JSON.stringify(event) + "\n\n").join("") +
      "data: [DONE]\n\n",
    {
      headers: { "content-type": "text/event-stream" },
    },
  );
}

type ChatState = {
  messages: {
    id: string;
    role: string;
    text: string;
    photo?: boolean;
    surfaces?: { title: string; items: string[]; selectable?: boolean }[];
  }[];
  pending: { id: string }[];
  error?: string;
  running: boolean;
  credential_id?: string;
  remote_available: boolean;
};

test("remote chat runs discovered hub reads, a scene preview and owner approval from a durable HTTP turn", async () => {
  let remote = true, membership = true, revoked = false, offline = false;
  let reservations = 0,
    persistentWrites = 0,
    pendingStatus = "",
    revokeCalls = 0;
  let caseName = "cloudy";
  let pauseEnrollment:
    | { reached: () => void; resume: Promise<void> }
    | undefined;
  const modelCalls: { turn: string; call: number }[] = [];
  const operations: string[] = [];
  const directory = mkdtempSync(join(tmpdir(), "lighting-remote-chat-"));
  function makeWorker() {
    return new Miniflare(convertV4MiniflareOptions({
      resourcePersistencePath: directory,
      isolatedResourcePersistencePath: directory,
      workers: [{
        name: "lighting-remote",
        modules: true,
        script: readFileSync(".wrangler/test-worker/index.js", "utf8"),
        compatibilityDate: "2026-10-01",
        compatibilityFlags: ["nodejs_compat"],
        bindings: {
          SUPABASE_URL: "https://fixture.invalid",
          SUPABASE_PUBLISHABLE_KEY: "fixture-publishable",
          OPENAI_API_KEY: "fixture-provider",
          RHYTHM_CHAT_MODEL: "fixture",
          ACCEPT_NEW_TURNS: "true",
          PILOT_PERCENT: "100",
          REMOTE_MCP_CHAT: "true",
          CHAT_CREDENTIAL_KEY: Buffer.alloc(32, 14).toString("base64"),
          RHYTHM_AI_GATEWAY_URL: gateway,
          RHYTHM_AI_GATEWAY_TOKEN: "fixture-gateway",
        },
        durableObjects: {
          CONVERSATIONS: { className: "LightingConversation", useSQLite: true },
          RESIDENT_INDEX: { className: "ConversationIndex", useSQLite: true },
          REMOTE_CONVERSATIONS: {
            className: "RemoteLightingChat",
            useSQLite: true,
          },
        },
        outboundService: async (request: Request) => {
          if (
            request.url ===
              "https://fixture.invalid/functions/v1/lighting-agent-access"
          ) {
            assert.equal(
              request.headers.get("authorization"),
              "Bearer fixture-resident",
            );
            const { action } = await request.json() as { action: string };
            if (action === "identity") return Response.json({ actor });
            if (!membership) return Response.json({}, { status: 403 });
            if (action === "agent_reserve") reservations++;
            return Response.json({
              actor,
              hub,
              mcp_url: remote ? endpoint : null,
            });
          }
          if (
            request.url ===
              new URL("/api/auth/lighting-chat-token", endpoint).href
          ) {
            assert.equal(request.method, "DELETE");
            assert.equal(
              request.headers.get("authorization"),
              "Bearer " + token,
            );
            revokeCalls++;
            revoked = true;
            return new Response(null, { status: 204 });
          }
          if (request.url === endpoint) {
            assert.equal(
              request.headers.get("authorization"),
              "Bearer " + token,
            );
            assert.equal(request.headers.get("apikey"), null);
            if (revoked) return new Response(null, { status: 401 });
            if (offline) return new Response(null, { status: 503 });
            if (request.method !== "POST") {
              return new Response(null, { status: 405 });
            }
            const { id, method, params } = await request.json() as {
              id?: string | number;
              method: string;
              params: Record<string, any>;
            };
            if (id === undefined) return new Response(null, { status: 202 });
            const result = (value: object) =>
              Response.json({ jsonrpc: "2.0", id, result: value });
            if (method === "initialize") {
              if (pauseEnrollment) {
                const pause = pauseEnrollment;
                pauseEnrollment = undefined;
                pause.reached();
                await pause.resume;
              }
              return result({
                protocolVersion: "2025-11-25",
                serverInfo: { name: "Fixture", version: "1.0" },
                capabilities: { tools: {}, resources: {} },
              });
            }
            if (method === "tools/list") return result({ tools: advertised });
            if (method === "resources/list") {
              return result({
                resources: [{ uri: guide, name: "Scene guidance" }],
              });
            }
            if (method === "resources/templates/list") {
              return result({ resourceTemplates: [] });
            }
            if (method === "resources/read") {
              assert.equal(params.uri, guide);
              return result({
                contents: [{
                  uri: guide,
                  text: "Use warmer lamps for cloudy scenes.",
                }],
              });
            }
            assert.equal(method, "tools/call");
            operations.push(params.name);
            const content = (value: object) =>
              result({
                content: [{ type: "text", text: JSON.stringify(value) }],
                isError: false,
              });
            switch (params.name) {
              case "read_rooms":
                return content({ rooms: [{ id: room, name: "Kitchen" }] });
              case "read_lighting_state":
                return content({
                  nodes: picker.items.map((name, i) => ({
                    id: "fixture-lamp-" + i, parent_id: room, name,
                    kind: "light_device",
                    light_capabilities: { individual_profile_overrides: false },
                  })),
                });
              case "plan_home_scene":
                assert.deepEqual(params.arguments, {
                  room,
                  palette: "warm amber",
                });
                return content({
                  plan_id: planId,
                  apply_arguments: { plan_id: planId },
                });
              case "apply_home_scene":
                assert.deepEqual(params.arguments, {
                  plan_id: planId,
                  confirmed: true,
                });
                pendingStatus = "awaiting_owner_approval";
                return content({ status: pendingStatus, plan_id: planId });
              case "read_plan_outcome":
                assert.deepEqual(params.arguments, { plan_id: planId });
                return content({ status: pendingStatus, plan_id: planId });
              default:
                assert.fail("Unexpected hub tool: " + params.name);
            }
          }
          assert.equal(request.url, gateway + "/responses");
          assert.equal(
            request.headers.get("authorization"),
            "Bearer fixture-provider",
          );
          assert.equal(
            request.headers.get("cf-aig-authorization"),
            "Bearer fixture-gateway",
          );
          assert.equal(
            request.headers.get("cf-aig-collect-log-payload"),
            "true",
          );
          const metadata = JSON.parse(request.headers.get("cf-aig-metadata")!);
          assert.equal(metadata.account, actor);
          assert.match(metadata.conversation, /^[0-9a-f]{64}$/);
          const body = await request.json() as {
            input: unknown;
            tools: { name: string }[];
            stream: boolean;
            store: boolean;
          };
          assert.equal(Boolean(body.stream), true);
          assert.equal(body.store, false);
          assert(body.tools.some(({ name }) => name === "read_rooms"));
          assert(body.tools.some(({ name }) => name === "read_hub_guidance"));
          modelCalls.push({ turn: metadata.turn, call: metadata.call });
          const input = JSON.stringify(body.input);
          if (caseName === "picker") {
            assert.match(JSON.stringify(body), /show_lighting_card with selectable/);
            assert.match(JSON.stringify(body), /profile_settings\.profile_overrides/);
            if (metadata.call === 1)
              return modelResponse({ name: "read_lighting_state", args: {} });
            assert.match(input, /Pantry/);
            return metadata.call === 2
              ? modelResponse({ name: "show_lighting_card", args: picker })
              : modelResponse("Choose the light that should stay white.");
          }
          if (caseName === "choice") {
            assert.match(input, /Which kitchen light/);
            assert.match(input, /single kitchen light/);
            assert.match(JSON.stringify((body.input as unknown[]).at(-1)), /Pantry/);
            assert.match(input, /individual_profile_overrides/);
            return modelResponse("This hub only controls that group together.");
          }
          if (caseName === "photo") {
            assert.match(input, /data:image\/jpeg;base64,/);
            return metadata.call === 1
              ? modelResponse({
                name: "show_lighting_card",
                args: { title: "Warm lighting", items: ["Amber lamp"] },
              })
              : modelResponse("A warm lamp would balance this photo.");
          }
          if (caseName === "declined") {
            assert.match(input, /The owner declined the change/);
            return modelResponse("You declined the plan.");
          }
          if (caseName === "approved") {
            assert.match(
              input,
              /The owner approved the change and the hub reported it applied/,
            );
            return modelResponse("The hub applied the approved plan.");
          }
          if (caseName === "loop") {
            return modelResponse({ name: "read_rooms", args: {} });
          }
          if (caseName === "offline") {
            offline = true;
            return modelResponse({ name: "read_rooms", args: {} });
          }
          if (caseName === "membership") {
            membership = false;
            return modelResponse({ name: "read_rooms", args: {} });
          }
          if (caseName === "revoked") {
            revoked = true;
            return modelResponse({ name: "read_rooms", args: {} });
          }
          assert.match(input, /cloudy out/);
          switch (metadata.call) {
            case 1:
              return modelResponse({
                name: "read_hub_guidance",
                args: { uri: guide },
              });
            case 2:
              assert.match(input, /warmer lamps/);
              return modelResponse({ name: "read_rooms", args: {} });
            case 3:
              assert.match(input, /Kitchen/);
              return modelResponse({
                name: "plan_home_scene",
                args: { room, palette: "warm amber" },
              });
            case 4:
              return modelResponse({
                name: "apply_home_scene",
                args: { plan_id: planId, confirmed: true },
              });
            default:
              assert.match(input, /awaiting_owner_approval/);
              return modelResponse(
                "The cloudy-day scene is ready for owner review.",
              );
          }
        },
      }],
    }));
  }

  let worker = makeWorker();
  async function post(
    operation: string,
    data: object = {},
    expected = 200,
    version = 3,
  ) {
    const form = data instanceof FormData ? new Response(data) : null;
    const response = await worker.dispatchFetch(
      "https://worker.test/v" + version + "/" + operation,
      {
        method: "POST",
        headers: {
          authorization: "Bearer fixture-resident",
          "x-rhythm-home": home,
          "x-rhythm-installation": "fixture-installation",
          "content-type": form?.headers.get("content-type") ??
            "application/json",
        },
        body: form
          ? new Uint8Array(await form.arrayBuffer())
          : JSON.stringify(data),
      },
    );
    assert.equal(response.status, expected, await response.clone().text());
    return response.json() as Promise<ChatState>;
  }

  async function finished() {
    for (let i = 0; i < 120; i++) {
      const state = await post("status");
      if (!state.running) return state;
      await delay(50);
    }
    assert.fail("Durable chat turn did not complete.");
  }

  const send = (text: string, id = crypto.randomUUID()) =>
    post("turn", { id, text }, 202);
  try {
    assert.equal((await post("open", {}, 200, 2) as any).remote_mcp_chat, true);
    remote = false;
    assert.equal((await post("open")).remote_available, false);
    await post("turn", { id: crypto.randomUUID(), text: cloudy }, 409);
    remote = true;
    const credentials = { credential_id: credentialId, token };
    await post("connect", {
      ...credentials,
      token: "rhythm_agent_" + "a".repeat(64),
    }, 400);
    assert.equal(
      (await post("connect", credentials)).credential_id,
      credentialId,
    );
    const firstTurn = crypto.randomUUID();
    const accepted = await send(cloudy, firstTurn);
    assert.equal(accepted.running, true);
    assert.deepEqual(accepted.messages, [{
      id: firstTurn,
      role: "user",
      text: cloudy,
    }]);
    await post("turn", { id: firstTurn, text: cloudy });
    const first = await finished();
    assert.equal(first.error, undefined);
    assert.deepEqual(first.pending.map(({ id }) => id), [planId]);
    assert.match(first.messages.at(-1)!.text, /ready for owner review/);
    assert.deepEqual(operations.slice(0, 3), [
      "read_rooms",
      "plan_home_scene",
      "apply_home_scene",
    ]);
    assert.equal(reservations, 1);
    assert.equal(persistentWrites, 0);
    assert.deepEqual(
      modelCalls.map(({ turn, call }) => [turn, call]),
      [1, 2, 3, 4, 5].map((call) => [firstTurn, call]),
    );

    await worker.dispose();
    worker = makeWorker();
    assert.deepEqual((await post("open")).messages, first.messages);

    pendingStatus = "declined";
    const declined = await post("status");
    assert.equal(declined.pending.length, 0);
    assert.match(declined.messages.at(-1)!.text, /owner declined/);
    assert.equal(persistentWrites, 0);
    caseName = "declined";
    await send("What happened to my plan?");
    assert.match((await finished()).messages.at(-1)!.text, /You declined/);

    caseName = "cloudy";
    planId = "fixture-review-2";
    await send(cloudy);
    assert.deepEqual((await finished()).pending.map(({ id }) => id), [planId]);
    pendingStatus = "applied";
    persistentWrites++;
    assert.match(
      (await post("status")).messages.at(-1)!.text,
      /hub reported it applied/,
    );
    caseName = "approved";
    await send("What did the hub do?");
    assert.match(
      (await finished()).messages.at(-1)!.text,
      /applied the approved plan/,
    );
    assert.equal(persistentWrites, 1);

    caseName = "photo";
    const form = new FormData();
    form.set(
      "turn",
      JSON.stringify({
        id: crypto.randomUUID(),
        text: "How would you light this?",
      }),
    );
    form.set(
      "photo",
      new Blob([
        new Uint8Array(
          jpeg.encode({
            width: 1,
            height: 1,
            data: Buffer.from([255, 192, 12, 255]),
          }).data,
        ),
      ], { type: "image/jpeg" }),
      "fixture.jpg",
    );
    await post("photo", form, 202);
    const photo = await finished();
    assert.equal(photo.messages.at(-2)?.photo, true);
    assert.match(photo.messages.at(-1)!.text, /balance this photo/);
    assert.deepEqual(photo.messages.at(-1)!.surfaces, [{
      title: "Warm lighting",
      items: ["Amber lamp"],
    }]);

    caseName = "picker";
    const beforePicker = operations.length;
    await send("Keep a single kitchen light white throughout the day.");
    const choices = await finished();
    assert.deepEqual(choices.messages.at(-1)?.surfaces, [picker]);
    assert.deepEqual(choices.pending, []);
    caseName = "choice";
    await send("Pantry");
    const selected = await finished();
    assert.match(selected.messages.at(-1)!.text, /only controls that group/);
    assert.equal(selected.messages.at(-1)?.surfaces, undefined);
    assert.deepEqual(operations.slice(beforePicker), ["read_lighting_state"]);

    caseName = "loop";
    const loopingTurn = crypto.randomUUID();
    await send("Read the rooms until I return", loopingTurn);
    assert.equal((await finished()).error, "turn_limit");
    assert.equal(
      modelCalls.filter(({ turn }) => turn === loopingTurn).length,
      8,
    );

    let before = operations.length;
    caseName = "offline";
    await send("Read the rooms");
    assert.equal((await finished()).error, "hub_unavailable");
    assert.equal(operations.length, before);
    offline = false;

    caseName = "membership";
    await send("Read the current rooms");
    for (let i = 0; i < 120 && membership; i++) await delay(50);
    await post("status", {}, 403);
    await delay(120);
    assert.equal(operations.length, before);
    membership = true;
    assert.equal((await finished()).error, "account_unavailable");

    caseName = "revoked";
    await send("Try to read the rooms again");
    assert.equal((await finished()).error, "credential_required");
    assert.equal(operations.length, before);
    assert.equal((await post("open")).credential_id, undefined);
    revoked = false;
    await post("connect", credentials);
    const cleared = await post("clear");
    assert.equal(cleared.credential_id, undefined);
    assert.equal(cleared.messages.length, 0);
    assert.equal(revokeCalls, 1);

    revoked = false;
    const arrival = Promise.withResolvers<void>(),
      gate = Promise.withResolvers<void>();
    pauseEnrollment = { reached: arrival.resolve, resume: gate.promise };
    const raced = post("connect", credentials, 409);
    await arrival.promise;
    try {
      assert.equal((await post("clear")).credential_id, undefined);
    } finally {
      gate.resolve();
    }
    await raced;
    assert.equal((await post("open")).credential_id, undefined);
    assert.equal(revokeCalls, 2);

    revoked = false;
    await post("connect", credentials);
    await post("forget", {}, 200, 1);
    await post("open", {}, 410);
    for (let i = 0; i < 120 && revokeCalls < 3; i++) await delay(50);
    assert.equal(revokeCalls, 3);
  } finally {
    await worker.dispose();
    rmSync(directory, { recursive: true, force: true });
  }
});
