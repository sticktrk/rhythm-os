import assert from "node:assert/strict";
import { mkdtempSync, rmSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Miniflare, convertV4MiniflareOptions } from "miniflare";
import jpeg from "jpeg-js";

const actor = crypto.randomUUID(),
  home = crypto.randomUUID(),
  hub = crypto.randomUUID();
const refs = [
  "r_" + "a".repeat(24),
  "r_" + "b".repeat(24),
  "r_" + "c".repeat(24),
];
const roomRequest = "Dim the lights where I keep the fern trays.";
const themeRequest = "Create a whole-home underwater grotto scene";
const draftStep = {
  target: "d_" + "e".repeat(24),
  operation: "plan_generated_home_scene",
  arguments: { color_1: "#146ba1", color_2: "#40e0b0", brightness_percent: 57 },
};
const roomSteps = refs.slice(0, 2).map((target) => ({
  target,
  operation: "adjust_room_brightness",
  arguments: { delta_percent: -10 },
}));

test("resident turns, image evidence, two-phone claims, lost replies and erasure use the Workers runtime", async () => {
  let allowed = true,
    reservations = 0,
    modelCalls = 0;
  const directory = mkdtempSync(join(tmpdir(), "lighting-agent-test-"));
  const create = (withKey = true) =>
    new Miniflare(
      convertV4MiniflareOptions({
        resourcePersistencePath: directory,
        isolatedResourcePersistencePath: directory,
        workers: [
          {
            name: "lighting",
            modules: true,
            script: readFileSync(".wrangler/test-worker/index.js", "utf8"),
            compatibilityDate: "2026-10-01",
            compatibilityFlags: ["nodejs_compat"],
            bindings: {
              SUPABASE_URL: "https://fixture.invalid",
              SUPABASE_PUBLISHABLE_KEY: "public",
              ...(withKey ? { OPENAI_API_KEY: "fixture-model-key" } : {}),
              RHYTHM_CHAT_MODEL: "fixture-vision-model",
              ACCEPT_NEW_TURNS: "true",
              PILOT_PERCENT: "100",
            },
            durableObjects: {
              CONVERSATIONS: {
                className: "LightingConversation",
                useSQLite: true,
              },
              RESIDENT_INDEX: {
                className: "ConversationIndex",
                useSQLite: true,
              },
            },
            outboundService: async (req: Request) => {
              if (req.url === "https://api.openai.com/v1/responses") {
                modelCalls++;
                assert.equal(req.method, "POST");
                assert.equal(
                  req.headers.get("authorization"),
                  "Bearer fixture-model-key",
                );
                assert.equal(req.headers.get("apikey"), null);
                const body = (await req.json()) as {
                  model: string;
                  store: boolean;
                  input: {
                    role: string;
                    content: string | { type: string; image_url?: string }[];
                  }[];
                };
                assert.equal(body.model, "fixture-vision-model");
                assert.equal(body.store, false);
                const message = body.input.at(-1)!;
                assert.equal(message.role, "user");
                let decision;
                if (Array.isArray(message.content)) {
                  assert.match(
                    message.content.find((x) => x.type === "input_image")
                      ?.image_url ?? "",
                    /^data:image\/jpeg;base64,/,
                  );
                  decision = { text: "Lighting advice", steps: [] };
                } else if (message.content === "Set the lights to") {
                  decision = { text: "", steps: [], select_home: false, room_query: null, missing_setting: true };
                } else if (message.content === "Dim the whole house") {
                  decision = {
                    text: "Dim the home",
                    steps: [{ ...roomSteps[0], target: "all_eligible_rooms" }],
                  };
                } else if (message.content === "Give the house an hour of dinner lighting") {
                  decision = {
                    text: "Dinner lighting.",
                    steps: [{
                      target: "all_eligible_rooms", operation: "preview_room_scene_draft",
                      arguments: { ...draftStep.arguments, duration_seconds: 3600 },
                    }],
                  };
                } else if (message.content === roomRequest) {
                  decision = {
                    text: "",
                    room_query: "potting room",
                    steps: [],
                  };
                } else if (message.content === themeRequest) {
                  decision = {
                    text: "Blue-green light",
                    palette: draftStep.arguments,
                  };
                } else {
                  decision = { text: "Lighting advice", steps: roomSteps };
                }
                return Response.json({
                  status: "completed",
                  output: [
                    {
                      type: "message",
                      role: "assistant",
                      status: "completed",
                      content: [
                        { type: "output_text", text: JSON.stringify(decision) },
                      ],
                    },
                  ],
                });
              }
              assert.equal(
                req.url,
                "https://fixture.invalid/functions/v1/lighting-agent-access",
              );
              if (req.headers.get("authorization") !== "Bearer resident")
                return Response.json({}, { status: 401 });
              const body = (await req.json()) as {
                action: string;
                home: string;
                instance: string;
              };
              if (body.action === "identity") return Response.json({ actor });
              if (!allowed || body.home !== home || body.instance !== "fixture")
                return Response.json({}, { status: 403 });
              if (body.action === "reserve") reservations++;
              return Response.json({ actor, hub });
            },
          },
        ],
      }),
    );
  let mf = create(false);
  let session = "";
  const post = async (
    op: string,
    data: unknown = {},
    auth = "resident",
    version = ["open", "turn", "photo"].includes(op) ? 2 : 1,
  ) => {
    const form = data instanceof FormData ? new Response(data) : null;
    return mf.dispatchFetch(`https://worker.test/v${version}/${op}`, {
      method: "POST",
      headers: {
        authorization: "Bearer " + auth,
        "x-rhythm-home": home,
        "x-rhythm-installation": "fixture",
        "x-rhythm-session": session,
        "content-type": form?.headers.get("content-type") ?? "application/json",
      },
      body: form
        ? new Uint8Array(await form.arrayBuffer())
        : JSON.stringify(data),
    });
  };
  try {
    const bad = await post("open", {}, "other");
    assert.equal(bad.status, 401, await bad.text());
    assert.equal((await post("open")).status, 503);
    assert.equal(modelCalls, 0);
    assert.equal(reservations, 0);
    await mf.dispose();
    mf = create();
    for (const op of ["open", "turn", "photo"]) {
      const legacy = await post(op, {}, "resident", 1);
      assert.equal(legacy.status, 403);
      assert.deepEqual(await legacy.json(), { error: "legacy_chat" });
    }
    assert.equal((await post("status", {}, "resident", 2)).status, 404);
    assert.equal(modelCalls, 0);
    assert.equal(reservations, 0);
    let res = await post("open");
    assert.equal(res.status, 200, await res.clone().text());
    const opened = (await res.json()) as any;
    session = opened.session;
    assert.equal(opened.inference_provider, "openai");
    assert.equal(opened.scene_drafts, true);
    assert.equal(opened.room_lookup, true);
    const turn = {
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: "Dim both rooms except the hall" }],
      targets: refs.map((ref, i) => ({
        ref,
        tools: i < 2 ? ["adjust_room_brightness"] : [],
      })),
    };
    res = await post("turn", turn);
    assert.equal(res.status, 200, await res.clone().text());
    const { plan } = (await res.json()) as any;
    assert.deepEqual(
      plan.steps.map((s: any) => s.target),
      refs.slice(0, 2),
    );
    assert.equal((await post("turn", turn)).status, 409);
    assert.equal(reservations, 1);
    assert.equal(modelCalls, 1);
    const body = { plan: plan.id, index: 0, digest: "f".repeat(64) };
    assert.equal((await post("claim", body)).status, 409);
    assert.equal((await post("prepare", body)).status, 200);
    const [a, b] = await Promise.all([
      post("claim", body),
      post("claim", body),
    ]);
    assert.deepEqual([a.status, b.status].sort(), [200, 409]);
    const { claim } = (await (a.status === 200 ? a : b).json()) as any;
    assert.equal(
      (await post("receipt", { ...body, claim, outcome: "acknowledged" }))
        .status,
      200,
    );
    assert.equal((await post("prepare", { ...body, index: 1 })).status, 200);
    assert.equal((await post("claim", { ...body, index: 1 })).status, 200);
    await mf.dispose();
    mf = create(); // New runtime process, same SQLite storage.
    const state = (await (await post("status")).json()) as any;
    assert.deepEqual(
      state.plan.steps.map((s: any) => s.status),
      ["acknowledged", "claimed"],
    );
    assert.equal(state.plan.steps[1].nonce, undefined);
    assert.equal((await post("claim", { ...body, index: 1 })).status, 409);
    allowed = false;
    assert.equal((await post("status")).status, 403);
    allowed = true;
    const pixels = jpeg.encode(
      { width: 2, height: 2, data: Buffer.alloc(16, 230) },
      80,
    ).data;
    const imageTurn = {
      ...turn,
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: "" }],
    };
    const photo = () => {
      const f = new FormData();
      f.set("turn", JSON.stringify(imageTurn));
      f.set("photo", new Blob([pixels], { type: "image/jpeg" }), "room.jpg");
      return f;
    };
    const invalid = photo();
    invalid.set(
      "photo",
      new Blob([new Uint8Array([1, 2, 3])], { type: "image/jpeg" }),
      "bad.jpg",
    );
    assert.equal((await post("photo", invalid)).status, 400);
    const large = photo();
    large.set(
      "photo",
      new Blob([new Uint8Array(1700000)], { type: "image/jpeg" }),
      "large.jpg",
    );
    assert.equal((await post("photo", large)).status, 413);
    const originalSession = session;
    session = crypto.randomUUID();
    assert.equal((await post("photo", photo())).status, 410);
    session = originalSession;
    res = await post("photo", photo());
    assert.equal(res.status, 200, await res.clone().text());
    assert.equal(((await res.json()) as any).proposed, false);
    assert.equal((await post("photo", photo())).status, 409);
    assert.equal(reservations, 2);
    assert.equal(modelCalls, 2);
    assert.equal(
      ((await (await post("status")).json()) as any).lastResult,
      "photo_advice",
    );
    assert.equal((await post("clear")).status, 200);
    assert.equal((await post("status")).status, 410);
    await mf.dispose();
    mf = create();
    assert.equal((await post("status")).status, 410);
    const reopened = (await (await post("open")).json()) as any;
    assert.notEqual(reopened.session, originalSession);
    assert.equal(reopened.plan, null);
    assert.deepEqual(reopened.history, []);
    session = reopened.session;
    res = await post("turn", {
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: themeRequest }],
      targets: [
        { ref: draftStep.target, included: true, tools: [draftStep.operation] },
      ],
    });
    assert.equal(res.status, 200, await res.clone().text());
    const draftReview = (await res.json()) as any;
    assert.deepEqual(draftReview.plan.steps, [
      { ...draftStep, status: "review" },
    ]);
    const draftState = (await (await post("status")).json()) as any;
    assert.equal(draftState.scene_drafts, undefined);
    assert.equal(JSON.stringify(draftState).includes(themeRequest), false);
    const save = {
      plan: draftReview.plan.id,
      index: 0,
      digest: "a".repeat(64),
    };
    const ownerSave = {
      plan: save.plan,
      index: 0,
      receipt: "hub-save",
      outcome: "verified",
    };
    assert.equal((await post("receipt", ownerSave)).status, 409);
    assert.equal((await post("prepare", save)).status, 200);
    const saveClaim = (await (await post("claim", save)).json()) as any;
    assert.equal((await post("receipt", ownerSave)).status, 409);
    assert.equal(
      (
        await post("receipt", {
          ...save,
          claim: saveClaim.claim,
          outcome: "awaiting_owner",
          receipt: ownerSave.receipt,
        })
      ).status,
      200,
    );
    const scene = "c_" + "d".repeat(24);
    const sceneTurn = {
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: `Apply ${scene} to the whole home.` }],
      targets: [
        { ref: scene, included: true, tools: ["plan_home_scene_edit"] },
      ],
    };
    allowed = false;
    assert.equal((await post("turn", sceneTurn)).status, 403);
    assert.equal(reservations, 3);
    allowed = true;
    res = await post("turn", sceneTurn);
    assert.equal(res.status, 200, await res.clone().text());
    const sceneReview = (await res.json()) as any;
    assert.equal(reservations, 4);
    assert.deepEqual(sceneReview.plan.steps, [
      {
        target: scene,
        operation: "plan_home_scene_edit",
        arguments: {},
        status: "review",
      },
    ]);
    assert.equal((await post("turn", sceneTurn)).status, 409);
    assert.equal(reservations, 4);
    // The draft has moved into history while the resident reviews another plan.
    assert.equal(
      (await post("receipt", { ...ownerSave, receipt: "wrong-handle" })).status,
      409,
    );
    assert.equal(
      (await post("receipt", { ...ownerSave, outcome: "queued" })).status,
      409,
    );
    res = await post("receipt", ownerSave);
    assert.equal(res.status, 200, await res.clone().text());
    const reconciled = (await res.json()) as any;
    assert.equal(
      reconciled.history.find((p: any) => p.id === save.plan).steps[0].status,
      "verified",
    );
    assert.equal(reconciled.plan.steps[0].status, "review");
    res = await post("receipt", ownerSave);
    assert.equal(res.status, 200);
    assert.equal(((await res.json()) as any).revision, reconciled.revision);
    assert.equal(
      (await post("receipt", { ...ownerSave, outcome: "rejected" })).status,
      409,
    );

    const apply = { ...save, plan: sceneReview.plan.id };
    assert.equal((await post("prepare", apply)).status, 200);
    const applyClaim = (await (await post("claim", apply)).json()) as any;
    const ownerApply = { plan: apply.plan, index: 0, receipt: "hub-apply" };
    assert.equal(
      (
        await post("receipt", {
          ...ownerApply,
          claim: applyClaim.claim,
          outcome: "awaiting_owner",
        })
      ).status,
      200,
    );
    res = await post("receipt", { ...ownerApply, outcome: "partial" });
    assert.equal(res.status, 200);
    assert.equal(((await res.json()) as any).plan.steps[0].status, "partial");
    res = await post("turn", {
      turn: crypto.randomUUID(),
      room_lookup: true,
      messages: [{ role: "user", text: roomRequest }],
      targets: [],
    });
    assert.equal(res.status, 200, await res.clone().text());
    const clarification = (await res.json()) as any;
    assert.equal(clarification.room_query, "potting room");
    assert.equal(clarification.proposed, false);
    assert.equal(clarification.plan.id, apply.plan);
    const progress = await (await post("status")).text();
    assert.doesNotMatch(progress, /room_query|room_lookup|potting room/);
    assert.ok(!progress.includes(roomRequest));
    assert.equal(modelCalls, 4); // One inference each for the room plan, photo, scene draft, and room lookup.
    assert.equal(opened.whole_home_adjustments, true);
    assert.equal(opened.timed_previews, true);
    const targets = Array.from({ length: 16 }, (_, i) => ({
      ref: "r_" + i.toString(16).padStart(24, "0"),
      included: true,
      tools: ["adjust_room_brightness"],
    }));
    res = await post("turn", {
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: "Dim the whole house" }],
      targets,
      whole_home_adjustments: true,
    });
    assert.equal(res.status, 200, await res.clone().text());
    const house = ((await res.json()) as any).plan;
    assert.equal(house.steps.length, targets.length);
    const batch = targets.map((_, i) => ({ digest: i.toString(16).repeat(64) }));
    const key = { plan: house.id, batch };
    assert.equal((await post("prepare", key)).status, 200);
    const stale = structuredClone(key);
    stale.batch[15].digest = "a".repeat(64);
    assert.equal((await post("claim", stale)).status, 409);
    // A failure at the very last step must not consume any earlier claims.
    const claims = await Promise.all([post("claim", key), post("claim", key)]);
    assert.deepEqual(claims.map((r) => r.status).sort(), [200, 409]);
    const nonces = ((await claims.find((r) => r.ok)!.json()) as any).claims as string[];
    assert.equal(new Set(nonces).size, 16);
    const receipt = { plan: house.id, batch: nonces.map((claim, i) =>
      ({ claim, outcome: i === 1 ? "uncertain" : "acknowledged" })) };
    const wrong = structuredClone(receipt);
    wrong.batch[15].claim = nonces[0];
    assert.equal((await post("receipt", wrong)).status, 409);
    const pending = ((await (await post("status")).json()) as any).plan.steps;
    assert.ok(pending.every((s: any) => s.status === "claimed" && !s.nonce));
    const received = await post("receipt", receipt);
    assert.equal(received.status, 200);
    const repeated = await post("receipt", receipt);
    assert.equal(((await repeated.json()) as any).revision, ((await received.json()) as any).revision);
    const recorded = ((await (await post("status")).json()) as any).plan.steps;
    assert.deepEqual(recorded.map((s: any) => s.status), receipt.batch.map((r) => r.outcome));
    // Status can still include an older plan. A clipped command never revives it.
    const incomplete = await post("turn", {
      turn: crypto.randomUUID(), voice_request: true, whole_home_adjustments: true,
      room_lookup: true, selected: null,
      messages: [{ role: "user", text: "Set the lights to" }],
      targets: targets.map(t => ({ ...t, included: false, tools: [] })),
    });
    assert.equal(incomplete.status, 200);
    const retry = await incomplete.json() as any;
    assert.equal(retry.proposed, false);
    assert.equal(retry.select_home, undefined);
    assert.equal(retry.room_query, undefined);
    assert.match(retry.text, /setting first/i);
    assert.deepEqual(((await (await post("status")).json()) as any).plan.steps, recorded);
    // Both generations must be able to claim the exact plan they reviewed.
    for (const phone of [{}, { timed_previews: true }]) {
      const response = await post("turn", {
        ...phone, turn: crypto.randomUUID(), voice_request: true, whole_home_adjustments: true,
        messages: [{ role: "user", text: "Give the house an hour of dinner lighting" }],
        targets: targets.map(t => ({ ...t, tools: ["preview_room_scene_draft"] })),
      });
      assert.equal(response.status, 200, await response.clone().text());
      const plan = ((await response.json()) as any).plan;
      const modern = "timed_previews" in phone;
      assert.match(plan.id, modern ? /^.{14}4/ : /^d00e10..-....-8...-[89ab]/);
      assert.equal(plan.steps.length, targets.length);
      for (const step of plan.steps) {
        assert.equal(step.arguments.duration_seconds, modern ? 3600 : undefined);
        assert.equal(Object.keys(step.arguments).length, modern ? 4 : 3);
      }
      const sceneKey = { plan: plan.id, batch };
      assert.equal((await post("prepare", sceneKey)).status, 200);
      if (!modern) {
        const changed = { plan: "d00011" + plan.id.slice(6), batch };
        assert.equal((await post("claim", changed)).status, 409);
      }
      assert.equal((await post("claim", sceneKey)).status, 200);
    }
    assert.equal((await post("forget")).status, 200);
    await new Promise((resolve) => setTimeout(resolve, 120));
    assert.equal((await post("status")).status, 410);
    assert.equal((await post("open")).status, 410);
  } finally {
    await mf.dispose();
    rmSync(directory, { recursive: true, force: true });
  }
});
