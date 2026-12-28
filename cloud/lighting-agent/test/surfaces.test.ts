import assert from "node:assert/strict";
import { mkdtempSync, rmSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Miniflare, convertV4MiniflareOptions } from "miniflare";
import { expandSurface } from "../src/surface.ts";

const actor = crypto.randomUUID(),
  home = crypto.randomUUID(),
  hub = crypto.randomUUID();
const room = "r_" + "a".repeat(24);
const tuningRequest = "Keep the kitchen brighter after dusk";
const surface = {
  component: "room_tuning" as const,
  target: room,
  setting: "minimum_brightness" as const,
  value: 40,
};

test("a room tuning surface becomes a phone-proposed plan without a second inference", async () => {
  let reservations = 0,
    modelCalls = 0;
  const prompts: string[] = [];
  const directory = mkdtempSync(join(tmpdir(), "lighting-agent-surface-"));
  const mf = new Miniflare(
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
            OPENAI_API_KEY: "fixture-model-key",
            ACCEPT_NEW_TURNS: "true",
            PILOT_PERCENT: "100",
          },
          durableObjects: {
            CONVERSATIONS: {
              className: "LightingConversation",
              useSQLite: true,
            },
            RESIDENT_INDEX: { className: "ConversationIndex", useSQLite: true },
          },
          outboundService: async (req: Request) => {
            if (req.url === "https://api.openai.com/v1/responses") {
              modelCalls++;
              const body = (await req.json()) as {
                input: { content: string }[];
              };
              prompts.push(body.input[0].content);
              const inspect = body.input.at(-1)?.content === "Explain the selected room.";
              const hasResult = body.input.some(message => typeof message.content === "string" && message.content.includes("Warm studio fixture"));
              const decision = inspect
                ? hasResult
                  ? {text:"The Warm studio fixture uses the active profile.", steps:[]}
                  : {text:"",steps:[],reads:[{target:room,operation:"explain_room_output"}]}
                : { text: "Choose a level.", steps: [], surface };
              return Response.json({
                status: "completed",
                output: [
                  {
                    type: "message",
                    role: "assistant",
                    content: [
                      { type: "output_text", text: JSON.stringify(decision) },
                    ],
                  },
                ],
              });
            }
            const body = (await req.json()) as { action: string };
            if (body.action === "reserve") reservations++;
            return Response.json({ actor, hub });
          },
        },
      ],
    }),
  );
  let session = "";
  const post = (op: string, data: unknown, version = 2) =>
    mf.dispatchFetch(`https://worker.test/v${version}/${op}`, {
      method: "POST",
      headers: {
        authorization: "Bearer resident",
        "x-rhythm-home": home,
        "x-rhythm-installation": "fixture",
        "x-rhythm-session": session,
        "content-type": "application/json",
      },
      body: JSON.stringify(data),
    });
  try {
    const opened = (await (await post("open", {})).json()) as any;
    assert.equal(opened.surfaces, true);
    assert.equal(opened.light_choices, true);
    assert.equal(opened.document_plans, true);
    assert.equal(opened.full_configuration, true);
    session = opened.session;
    const turn = (surfaces?: boolean) => ({
      turn: crypto.randomUUID(),
      messages: [{ role: "user", text: tuningRequest }],
      targets: [{ ref: room, tools: [], included: true }],
      ...(surfaces === undefined ? {} : { surfaces }),
    });

    // An older phone gets today's reply even if the model offers a surface.
    let res = await post("turn", turn());
    assert.equal(res.status, 200, await res.clone().text());
    let reply = (await res.json()) as any;
    assert.equal("a2ui" in reply, false);
    assert.equal(reply.text, "Choose a level.");
    assert.doesNotMatch(prompts[0], /surface/);

    const surfaced = turn(true);
    res = await post("turn", surfaced);
    assert.equal(res.status, 200, await res.clone().text());
    reply = (await res.json()) as any;
    assert.deepEqual(reply.a2ui, expandSurface(surface, surfaced.turn));
    assert.equal(reply.proposed, false);
    assert.equal(reply.plan, null);
    assert.equal(reply.lastResult, "advice");
    assert.match(prompts[1], /room tuning control/);
    assert.equal(modelCalls, 2);
    assert.equal(reservations, 2);

    const step = {
      target: room,
      operation: "plan_room_tuning",
      arguments: { setting: "minimum_brightness", value: 40 },
    };
    const proposal = { id: crypto.randomUUID(), step };
    assert.equal((await post("propose", proposal, 1)).status, 404);
    for (const invalid of [
      { ...proposal, step: { ...step, operation: "adjust_room_brightness" } },
      { ...proposal, step: { ...step, arguments: { ...step.arguments, value: 0 } } },
      { ...proposal, text: tuningRequest },
    ])
      assert.equal((await post("propose", invalid)).status, 400);
    res = await post("propose", proposal);
    assert.equal(res.status, 200, await res.clone().text());
    const proposed = (await res.json()) as any;
    assert.equal(proposed.proposed, true);
    assert.equal("text" in proposed || "a2ui" in proposed, false);
    assert.equal(proposed.lastResult, "review");
    assert.deepEqual(proposed.plan.steps, [{ ...step, status: "review" }]);
    assert.equal(modelCalls, 2);
    assert.equal(reservations, 2);

    // Idempotent on id, and no second plan while a review is pending.
    res = await post("propose", proposal);
    assert.equal(res.status, 409);
    assert.equal(((await res.json()) as any).reason, "turn_already_received");
    res = await post("propose", { ...proposal, id: crypto.randomUUID() });
    assert.equal(res.status, 409);
    assert.equal(((await res.json()) as any).reason, "review_pending");
    assert.equal((await post("turn", turn(true))).status, 409);

    const body = { plan: proposed.plan.id, index: 0, digest: "c".repeat(64) };
    assert.equal((await post("prepare", body, 1)).status, 200);
    const { claim } = (await (await post("claim", body, 1)).json()) as any;
    assert.equal(
      (
        await post(
          "receipt",
          { ...body, claim, outcome: "awaiting_owner", receipt: "hub-tuning" },
          1,
        )
      ).status,
      200,
    );
    res = await post(
      "receipt",
      { plan: body.plan, index: 0, receipt: "hub-tuning", outcome: "verified" },
      1,
    );
    assert.equal(res.status, 200, await res.clone().text());
    assert.equal(((await res.json()) as any).plan.steps[0].status, "verified");
    assert.equal(reservations, 2);

    const catalog=await mf.dispatchFetch("https://worker.test/a2ui/catalog/v1.json");
    assert.equal(catalog.status,200);
    assert.ok(((await catalog.json()) as any).$defs.DayComparison);
    const contract={operations:[{id:"plan_evening_fixture",description:"Review evening preferences.",
      guidance_topics:[],input_schema:{type:"object",additionalProperties:false,required:["change"],
        properties:{change:{type:"object",additionalProperties:false,properties:{minimum:{type:"number",minimum:1,maximum:100}}}}}}],
      guidance_topics:[]};
    const docStep={operation:"plan_evening_fixture",target:room,arguments:{change:{minimum:33}}};
    const docProposal={id:crypto.randomUUID(),step:docStep,contract};
    assert.equal((await post("propose",{...docProposal,step:{...docStep,arguments:{change:{minimum:200}}}})).status,400);
    assert.equal((await post("propose",{...docProposal,step:{...docStep,operation:"plan_unavailable"}})).status,400);
    res=await post("propose",docProposal);
    assert.equal(res.status,200,await res.clone().text());
    const documentPlan=(await res.json()) as any;
    assert.deepEqual(documentPlan.plan.steps,[{...docStep,status:"review"}]);
    assert.equal(JSON.stringify(documentPlan).includes("input_schema"),false);
    assert.equal(reservations,2);

    res = await post("cancel", {plan:documentPlan.plan.id}, 1);
    assert.equal(res.status,200);
    const inspect = {
      turn: crypto.randomUUID(),
      messages:[{role:"user",text:"Explain the selected room."}],
      targets:[{ref:room,name:"Studio",included:true,tools:[],configuration:{
        documents:{room:{room_id:room,description:"Warm studio fixture",light_breaker_enabled:true}}
      }}],
    };
    res = await post("turn", inspect);
    assert.equal(res.status, 200, await res.clone().text());
    assert.match((await res.json() as any).text, /Warm studio fixture/);
    assert.equal(reservations,4);
    const status = await post("status", {}, 1);
    assert.equal(status.status,200);
    assert.doesNotMatch(await status.text(), /Studio|Warm studio fixture|light_breaker_enabled|Explain the selected room/);
  } finally {
    await mf.dispose();
    rmSync(directory, { recursive: true, force: true });
  }
});

test("the phone and the Worker publish the same control catalog", () => {
  // The Worker rejects a field it does not list, so a catalog that differs
  // from the phone's copy turns every shared-configuration turn into a 400.
  const worker = new URL("../src/control-catalog.json", import.meta.url);
  const phone = new URL(
    "../../../app/flutter/rhythm_app/assets/assistant_controls.json",
    import.meta.url,
  );
  assert.deepEqual(
    JSON.parse(readFileSync(phone, "utf8")),
    JSON.parse(readFileSync(worker, "utf8")),
  );
});
