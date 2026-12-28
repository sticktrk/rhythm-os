import assert from "node:assert/strict";
import { test } from "node:test";
import {
  documentProposalSchema,
  infer,
  replayLegacyInstructions,
  turnSchema,
  validateSteps,
  type Turn,
} from "../src/planner.ts";
import { expandSurface, proposeSchema } from "../src/surface.ts";

const room = "r_" + "1".repeat(24),
  sensor = "m_" + "2".repeat(24),
  scene = "c_" + "3".repeat(24),
  schedule = "s_" + "4".repeat(24);
const turn: Turn = {
  turn: crypto.randomUUID(),
  messages: [{ role: "user", text: "Help with my lights" }],
  targets: [
    { ref: room, tools: [], included: true },
    { ref: sensor, tools: ["start_motion_walk", "plan_motion_target"] },
    { ref: scene, tools: ["plan_home_scene_edit"] },
    { ref: schedule, tools: ["plan_light_schedule_edit"] },
  ],
};
const step = (
  target: string,
  operation: string,
  args: Record<string, number | string>,
) => ({ target, operation, arguments: args });

const draft = "d_" + "5".repeat(24);
const creation = "plan_generated_home_scene";
const draftTurn: Turn = {
  turn: crypto.randomUUID(),
  messages: [
    { role: "user", text: "Create a whole-home Northern Lights scene" },
  ],
  targets: [{ ref: draft, included: true, tools: [creation] }],
};
const palette = {
  color_1: "#0b8457",
  color_2: "#5F4B8B",
  brightness_percent: 55,
};

type ModelRequest = {
  input: { role: string; content: unknown }[];
};
function modelReply(
  decision: unknown,
  receive?: (body: ModelRequest) => void,
): typeof fetch {
  return async (_url, init) => {
    receive?.(JSON.parse(String(init?.body)));
    return Response.json({
      status: "completed",
      output: [
        {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: JSON.stringify(decision) }],
        },
      ],
    });
  };
}
const plan = (provider: typeof fetch, turn: Turn, photo?: string) =>
  infer({ OPENAI_API_KEY: "test-only" }, turn, photo, provider);

test("the OpenAI planner sends bounded context and reads the final answer after reasoning", async () => {
  const request: Turn = {
    ...turn,
    messages: [
      { role: "user", text: "Help me choose a warmer color." },
      { role: "assistant", text: "What color is the wall?" },
      { role: "user", text: "" },
    ],
  };
  const answer = { text: "Amber would complement that wall.", steps: [] };
  const message = (text: string, phase: string) => ({
    type: "message",
    role: "assistant",
    phase,
    content: [{ type: "output_text", text }],
  });
  const provider: typeof fetch = async (url, init) => {
    assert.equal(url, "https://api.openai.com/v1/responses");
    assert.equal(init?.method, "POST");
    assert.equal(init?.redirect, "manual");
    assert.equal(
      new Headers(init?.headers).get("authorization"),
      "Bearer test-only",
    );
    assert.ok(init?.signal);
    const body = JSON.parse(String(init.body));
    assert.equal(body.model, "gpt-6.2-sol");
    assert.deepEqual(body.reasoning, { effort: "low" });
    assert.equal(body.store, false);
    assert.equal(body.text.format.type, "json_schema");
    assert.equal(body.text.format.strict, true);
    assert.ok(body.max_output_tokens > 0);
    assert.equal(body.input[0].role, "developer");
    assert.match(body.input[0].content, /JSON/);
    assert.deepEqual(body.input.slice(1), [
      { role: "user", content: request.messages[0].text },
      { role: "assistant", content: request.messages[1].text },
      {
        role: "user",
        content: [
          {
            type: "input_text",
            text: "Here is the photo for our conversation.",
          },
          {
            type: "input_image",
            image_url: "data:image/jpeg;base64,fixture",
            detail: "auto",
          },
        ],
      },
    ]);
    assert.doesNotMatch(String(init.body), /test-only|previous_response_id/);
    return Response.json({
      status: "completed",
      output: [
        { type: "reasoning", summary: [] },
        message("Looking at the wall.", "commentary"),
        message(JSON.stringify(answer), "final_answer"),
      ],
    });
  };
  assert.deepEqual(await plan(provider, request, "fixture"), answer);
});

test("an incomplete, refused, or malformed provider response cannot yield a decision", async () => {
  const complete = {
    type: "message",
    role: "assistant",
    content: [{ type: "output_text", text: '{"text":"Review","steps":[]}' }],
  };
  for (const envelope of [
    { status: "incomplete", output: [complete] },
    { status: "completed", output: [{ ...complete, status: "incomplete" }] },
    { status: "completed", output: [{ type: "reasoning" }] },
    { status: "completed", output: [complete, complete] },
    {
      status: "completed",
      output: [{ ...complete, content: [{ type: "refusal" }] }],
    },
    {
      status: "completed",
      output: [
        { ...complete, content: [{ type: "output_text", text: "not json" }] },
      ],
    },
  ]) {
    await assert.rejects(
      plan(async () => Response.json(envelope), turn),
      /invalid_proposal/,
    );
  }
  let calls = 0;
  const unavailable: typeof fetch = async () => {
    calls++;
    return new Response("sensitive provider details", { status: 429 });
  };
  await assert.rejects(infer({}, turn, undefined, unavailable), {
    message: "inference_unavailable",
  });
  assert.equal(calls, 0);
  await assert.rejects(plan(unavailable, turn), {
    message: "inference_unavailable",
  });
  assert.equal(calls, 1);
});

test("a phone can resolve an inferred room before a lighting proposal", async () => {
  const otherRoom = "r_" + "9".repeat(24);
  const query = "Dim the lights where I cook";
  const previous = {
    ref: room,
    tools: ["adjust_room_brightness"],
    included: true,
  };
  const request = turnSchema.parse({
    ...turn,
    room_lookup: true,
    selected: room,
    targets: [previous, { ref: otherRoom, tools: [], included: false }],
    messages: [{ role: "user", text: query }],
  });
  let systemText = "";
  const answer = (response: unknown) =>
    modelReply(response, ({ input }) => {
      systemText = String(input[0].content);
    });
  for (const room_query of ["kitchen", ""]) {
    const decision = await plan(
      answer({ text: "", steps: [], room_query }),
      request,
    );
    assert.deepEqual(decision, { text: "", steps: [], room_query });
    assert.match(systemText, /new room takes precedence/);
    assert.ok(!systemText.includes(otherRoom));
  }
  const dim = step(room, "adjust_room_brightness", { delta_percent: -10 });
  const clarify = answer({ text: "Which room?", steps: [], room_query: "" });
  const uncertain = {
    ...request,
    messages: [{ role: "user" as const, text: "Dim the room where I relax." }],
  };
  assert.deepEqual(await plan(clarify, uncertain), {
    text: "Which room?",
    steps: [],
    room_query: "",
  });
  assert.match(systemText, /clues conflict, point to several plausible rooms/);
  assert.match(systemText, /Never guess a room type or fall back to selected/);

  const unscoped = {
    ...request,
    messages: [{ role: "user" as const, text: "Dim the lights." }],
    targets: [previous],
  };
  for (const candidate of [unscoped, { ...request, sole_room: true }]) {
    await plan(clarify, candidate);
    assert.doesNotMatch(systemText, /home's only room/);
  }
  assert.deepEqual(
    (
      await plan(
        answer({ text: "Review this change.", steps: [dim] }),
        turnSchema.parse({ ...unscoped, sole_room: true }),
      )
    ).steps,
    [dim],
  );
  assert.match(systemText, /phone confirmed selected is the home's only room/);
  assert.match(systemText, /Still look up any new location/);
  await assert.rejects(
    plan(answer({ text: "Review.", steps: [dim] }), {
      ...unscoped,
      targets: [{ ...previous, included: false }],
    }),
    /invalid_proposal/,
  );
  const grounded = { ...request, room_lookup: false };
  assert.deepEqual(
    (
      await plan(
        answer({ text: "Review this change.", steps: [dim] }),
        grounded,
      )
    ).steps,
    [dim],
  );
  assert.match(systemText, /phone matched the room/);
  assert.doesNotMatch(systemText, /room_query/);

  for (const invalid of [
    { text: "Review", steps: [dim], room_query: "kitchen" },
    { text: "", steps: [], room_query: "x".repeat(81) },
  ]) {
    await assert.rejects(plan(answer(invalid), request));
  }

  for (const candidate of [
    { ...request, room_lookup: undefined },
    grounded,
    { ...request, messages: [{ role: "user" as const, text: "Dim " + room }] },
    { ...request, targets: [previous, { ...previous, ref: otherRoom }] },
    {
      ...request,
      motion: {
        sensor,
        room,
        stage: "waiting" as const,
        fresh: 0,
        detected: false,
        missing_target: false,
      },
    },
  ]) {
    assert.deepEqual(await plan(clarify, candidate), {
      text: "Which room?",
      steps: [],
    });
    assert.doesNotMatch(systemText, /room_query/);
  }
  assert.deepEqual(await plan(clarify, request, "photo"), {
    text: "Which room?",
    steps: [],
  });
});

test("a whole-home scene design needs only a palette from the model", async () => {
  const proposal = step(draft, creation, palette);
  const ai = modelReply(
    { text: "Emerald and violet at a soft brightness.", palette },
    ({ input }) => {
      const instructions = String(input[0].content);
      assert.match(instructions, /Make a scene/);
      assert.match(instructions, /color_1/);
      assert.doesNotMatch(
        instructions,
        /plan_generated_home_scene|plan_home_scene_edit|adjust_room_warmth|d_[a-f0-9]{24}/,
      );
      assert.equal(input.at(-1)?.content, draftTurn.messages[0].text);
    },
  );
  assert.deepEqual((await plan(ai, turnSchema.parse(draftTurn))).steps, [
    proposal,
  ]);

  const clarify = modelReply({
    text: "Which colors do you have in mind?",
    palette: null,
  });
  assert.deepEqual((await plan(clarify, draftTurn)).steps, []);
  const uncaptioned = {
    ...draftTurn,
    messages: [{ role: "user" as const, text: "" }],
  };
  const proposesDraft = modelReply({ text: "I see colorful lights.", palette });
  assert.deepEqual((await plan(proposesDraft, uncaptioned, "photo")).steps, []);
  await assert.rejects(plan(proposesDraft, uncaptioned), /message_required/);
  for (const response of [
    { text: "A palette", steps: [proposal] },
    { text: "A palette", palette, target: scene },
    { text: "A palette", palette: { ...palette, brightness_percent: 120 } },
  ]) {
    await assert.rejects(plan(modelReply(response), draftTurn));
  }
});

test("generated proposals contain only two to four consecutive hex colors and bounded brightness", () => {
  const validate = (args: Record<string, string | number>) =>
    validateSteps([step(draft, creation, args)], draftTurn);
  for (const args of [
    { ...palette, brightness_percent: 1 },
    { ...palette, color_3: "#00FF99", brightness_percent: 100 },
    { ...palette, color_3: "#00FF99", color_4: "#7788ff" },
  ])
    assert.deepEqual(validate(args), [step(draft, creation, args)]);
  for (const args of [
    { color_1: "#112233", brightness_percent: 50 },
    { ...palette, color_2: "#000" },
    { ...palette, color_3: "orange" },
    { ...palette, color_4: "#ABCDEF" },
    { ...palette, name: "My theme" },
    { ...palette, brightness_percent: 50.5 },
    { ...palette, brightness_percent: 0 },
    { ...palette, brightness_percent: 101 },
  ])
    assert.throws(() => validate(args));

  const [target] = draftTurn.targets;
  for (const targets of [
    [{ ...target, included: false }],
    [{ ...target, ref: scene }],
    [{ ...target, tools: [] }],
    [{ ...target, tools: [creation, "plan_home_scene_edit"] }],
    [target, { ref: room, tools: ["control_room_power"] }],
  ])
    assert.throws(() =>
      validateSteps([step(targets[0].ref, creation, palette)], {
        ...draftTurn,
        targets,
      }),
    );
});

test("an explicitly chosen whole-home scene creates a review without inference", async () => {
  let calls = 0;
  const ai = modelReply({ text: "Lighting advice", steps: [] }, () => {
    calls++;
  });
  const choice = {
    ref: scene,
    tools: ["plan_home_scene_edit"],
    included: true,
  };
  const message = `Apply ${scene} to the whole home.`;
  const request = (text: string, targets: Turn["targets"], photo?: string) =>
    plan(ai, { ...turn, messages: [{ role: "user", text }], targets }, photo);

  const review = await request(message, [{ ref: room, tools: [] }, choice]);
  assert.deepEqual(review.steps, [step(scene, "plan_home_scene_edit", {})]);
  assert.equal(calls, 0);

  for (const result of [
    await request(message, [choice], "photo"),
    await request(message + " Except the hall.", [choice]),
    await request(message, [{ ...choice, ref: "c_" + "9".repeat(24) }]),
    await request(message, [{ ...choice, included: false }]),
    await request(message, [{ ...choice, tools: [] }]),
    await request(message, [{ ...choice, tools: [...choice.tools, "other"] }]),
    await request(message, [
      choice,
      { ref: room, tools: ["control_room_power"] },
    ]),
  ]) {
    assert.equal(result.text, "Lighting advice");
    assert.deepEqual(result.steps, []);
  }
  assert.equal(calls, 7);
});

test("motion repair requires a walk that identified the missing intended target", () => {
  const repair = step(sensor, "plan_motion_target", { room });
  assert.throws(() => validateSteps([repair], turn));
  const walked = {
    ...turn,
    motion: {
      sensor,
      room,
      detected: true,
      missing_target: true,
      stage: "detected" as const,
      fresh: 0,
    },
  };
  assert.deepEqual(validateSteps([repair], walked), [repair]);
  assert.throws(() =>
    validateSteps([repair], {
      ...walked,
      targets: walked.targets.map((t) => ({ ...t, included: false })),
    }),
  );
  assert.throws(() =>
    validateSteps([repair], {
      ...walked,
      motion: { ...walked.motion, missing_target: false },
    }),
  );
});
test("saved settings require a named, offered capability and a bounded edit", () => {
  const shift = step(schedule, "plan_light_schedule_edit", {
    delta_minutes: -15,
    transition: "sleep",
  });
  assert.deepEqual(validateSteps([shift], turn), [shift]);
  assert.throws(() =>
    validateSteps(
      [{ ...shift, arguments: { delta_minutes: -800, transition: "all" } }],
      turn,
    ),
  );
  assert.throws(() =>
    validateSteps([shift, step(scene, "plan_home_scene_edit", {})], turn),
  );
  assert.throws(() =>
    validateSteps([step(room, "plan_home_scene_edit", {})], turn),
  );
});

const tuning = {
  component: "room_tuning",
  target: room,
  setting: "minimum_brightness",
  value: 40,
};
const tuningTurn: Turn = {
  ...turn,
  surfaces: true,
  messages: [{ role: "user", text: "Keep the kitchen brighter after dusk" }],
};

test("the room tuning expander produces the shared A2UI fixture", () => {
  const surfaceId = "tuning-11111111-1111-4111-8111-111111111111";
  const component = {
    id: "root",
    component: "RoomTuning",
    target: "r_0123456789abcdef01234567",
    setting: "minimum_brightness",
    suggested: 40,
    roomName: { "@path": "/household/room_name" },
    value: { "@path": "/household/value" },
    current: { "@path": "/household/current" },
    minimum: { "@path": "/household/minimum" },
    maximum: { "@path": "/household/maximum" },
    onReview: { event: { name: "review_room_tuning" } },
  };
  const fixture = [
    {
      version: "1.0",
      createSurface: {
        surfaceId,
        catalogId: "https://rhythm.lighting/a2ui/catalog/v1.json",
      },
    },
    {
      version: "1.0",
      updateComponents: { surfaceId, components: [component] },
    },
  ];
  const intent = {
    component: "room_tuning" as const,
    target: "r_0123456789abcdef01234567",
    setting: "minimum_brightness" as const,
  };
  const uuid = "11111111-1111-4111-8111-111111111111";
  assert.deepEqual(expandSurface({ ...intent, value: 40 }, uuid), fixture);
  const { suggested, ...unsuggested } = component;
  assert.equal(suggested, 40);
  assert.deepEqual(expandSurface({ ...intent, value: null }, uuid), [
    fixture[0],
    { version: "1.0", updateComponents: { surfaceId, components: [unsuggested] } },
  ]);
  assert.doesNotMatch(
    JSON.stringify(expandSurface({ ...intent, value: 40 }, uuid)),
    /updateDataModel|dataModel/,
  );
});

test("a room tuning surface replaces steps only when the phone supports surfaces", async () => {
  let systemText = "";
  const answer = (response: unknown) =>
    modelReply(response, ({ input }) => {
      systemText = String(input[0].content);
    });
  const reply = { text: "Adjust the evening level.", steps: [], surface: tuning };
  assert.deepEqual(await plan(answer(reply), tuningTurn), {
    ...reply,
    steps: [],
  });
  assert.match(systemText, /room tuning control/);
  assert.match(systemText, /Never combine a surface with steps/);
  const width = { ...tuning, setting: "evening_brightness_width", value: 0.2 };
  for (const surface of [
    { ...tuning, value: null },
    { ...tuning, value: 1 },
    { ...tuning, value: 100 },
    width,
    { ...width, value: 2 },
    { ...width, value: 1.35 },
  ])
    assert.deepEqual(
      (await plan(answer({ text: "", steps: [], surface }), tuningTurn))
        .surface,
      surface,
    );
  // No surface is fine, and null means none.
  assert.deepEqual(
    await plan(answer({ text: "Advice", steps: [], surface: null }), tuningTurn),
    { text: "Advice", steps: [] },
  );

  const other = "r_" + "9".repeat(24);
  const dim = step(room, "adjust_room_brightness", { delta_percent: -10 });
  const offered = {
    ...tuningTurn,
    targets: [{ ref: room, tools: ["adjust_room_brightness"], included: true }],
  };
  for (const invalid of [
    { ...tuning, target: other },
    { ...tuning, target: sensor },
    { ...tuning, value: 0 },
    { ...tuning, value: 101 },
    { ...tuning, value: 40.5 },
    { ...tuning, value: "40" },
    { ...width, value: 0.1 },
    { ...width, value: 2.5 },
    { ...tuning, setting: "maximum_brightness" },
    { ...tuning, component: "scene" },
    { ...tuning, room_name: "Kitchen" },
    [tuning, tuning],
  ])
    await assert.rejects(
      plan(answer({ text: "", steps: [], surface: invalid }), offered),
      /invalid_surface/,
    );
  await assert.rejects(
    plan(answer({ text: "", steps: [dim], surface: tuning }), offered),
    /invalid_surface/,
  );
  await assert.rejects(
    plan(
      answer({ text: "", steps: [], surface: tuning }),
      { ...tuningTurn, targets: [{ ref: room, tools: [], included: false }] },
    ),
    /invalid_surface/,
  );

  // Without the capability the prompt and decision are exactly as before.
  const prompts: string[] = [];
  for (const candidate of [turn, { ...turn, surfaces: false }]) {
    const decision = await plan(
      answer({ text: "Advice", steps: [], surface: tuning }),
      { ...candidate, messages: tuningTurn.messages },
    );
    assert.deepEqual(decision, { text: "Advice", steps: [] });
    assert.doesNotMatch(systemText, /surface|room tuning/);
    prompts.push(systemText);
  }
  assert.equal(prompts[0], prompts[1]);
  await plan(answer({ text: "Advice", steps: [] }), tuningTurn);
  assert.equal(systemText.startsWith(prompts[0].split(" Tool definitions:")[0]), true);
});

test("room tuning is a phone-built proposal and never a model step", async () => {
  const tune = step(room, "plan_room_tuning", {
    setting: "minimum_brightness",
    value: 40,
  });
  const offered = {
    ...tuningTurn,
    targets: [{ ref: room, tools: ["plan_room_tuning"], included: true }],
  };
  assert.throws(() => validateSteps([tune], offered), /invalid_procedure/);
  await assert.rejects(
    plan(modelReply({ text: "Review", steps: [tune] }), offered),
    /invalid_procedure/,
  );
  const id = crypto.randomUUID();
  assert.deepEqual(proposeSchema.parse({ id, step: tune }), { id, step: tune });
  for (const args of [
    { setting: "evening_brightness_width", value: 0.2 },
    { setting: "evening_brightness_width", value: 2 },
    { setting: "minimum_brightness", value: 1 },
  ])
    assert.ok(proposeSchema.safeParse({ id, step: { ...tune, arguments: args } }).success);
  for (const body of [
    { id: "turn-1", step: tune },
    { id, step: { ...tune, operation: "adjust_room_brightness" } },
    { id, step: { ...tune, target: scene } },
    { id, step: { ...tune, arguments: { ...tune.arguments, value: null } } },
    { id, step: { ...tune, arguments: { ...tune.arguments, value: 40.5 } } },
    { id, step: { ...tune, arguments: { ...tune.arguments, value: 0 } } },
    { id, step: { ...tune, arguments: { setting: "evening_brightness_width", value: 3 } } },
    { id, step: { ...tune, arguments: { ...tune.arguments, room: "Kitchen" } } },
    { id, step: { ...tune, status: "review" } },
    { id, step: tune, text: "hello" },
    { id, steps: [tune] },
  ])
    assert.equal(proposeSchema.safeParse(body).success, false);
});

test("a selected hub's typed plan controls schema, guidance, and the proposed document", async () => {
  const planId = "plan_example_room_curve";
  const op = {
    id: planId, description:"Review this room's daily curve.", guidance_topics:["curve"],
    input_schema: {
      type:"object", required:["override"],additionalProperties:false,
      properties:{override:{anyOf:[{type:"null"},{type:"object",additionalProperties:false,
        properties:{samples:{type:"array",items:{type:"number",minimum:0,maximum:100}}} }]}},
    },
  };
  const request = turnSchema.parse({
    ...turn, targets:[{ref:room,included:true,tools:[planId]}],
    contract:{operations:[op,{...op,id:"plan_other",guidance_topics:["unrelated"]}],
      guidance_topics:[{id:"curve",title:"Curve",text:"Solar midnight clears offsets."},
        {id:"unrelated",title:"Plumbing",text:"Description of unrelated operation."}]},
  });
  const doc = {override:{samples:[35,60,45]}};
  const encoded = {target:room,operation:planId,document:{fields:[{key:"override",
    value:{fields:[{key:"samples",value:[35,60,45]}]}}]}};
  const decision = await plan(modelReply({text:"Review the day.",steps:[encoded]}, body => {
    assert.match(String(body.input[0].content),/Solar midnight/);
    assert.doesNotMatch(String(body.input[0].content),/Plumbing|plan_other/);
    const request = body as unknown as {text:{format:{schema:object;strict:boolean}}};
    assert.equal(request.text.format.strict,true);
    assert.match(JSON.stringify(request.text.format.schema),/plan_example_room_curve/);
  }),request);
  assert.deepEqual(JSON.parse(JSON.stringify(decision.steps)),[{target:room,operation:planId,arguments:doc}]);
  const proposal = (args:unknown, operation=planId) => ({
    id:crypto.randomUUID(),step:{target:room,operation,arguments:args},contract:request.contract,
  });
  assert.ok(documentProposalSchema.safeParse(proposal(doc)).success);
  assert.ok(documentProposalSchema.safeParse(proposal({override:null})).success);
  assert.ok(!documentProposalSchema.safeParse(proposal({override:{samples:[101]}})).success);
  assert.ok(!documentProposalSchema.safeParse(proposal({override:{unknown:true}})).success);
  assert.ok(!documentProposalSchema.safeParse(proposal(doc,"apply_example_room_curve")).success);
  assert.ok(!documentProposalSchema.safeParse(proposal(doc,"plan_unadvertised")).success);
  assert.throws(()=>validateSteps(decision.steps,{...request,targets:[{ref:room,included:false,tools:[planId]}]}));
  assert.throws(()=>turnSchema.parse({...request,contract:{operations:[{...op,input_schema:{
    type:"object",additionalProperties:false,properties:{override:{$ref:"https://example.invalid"}}}}],guidance_topics:[]}}));
  const refused = await plan(modelReply({text:"This hub cannot schedule by weekday.",steps:[],
    unsupported:"weekday_schedule"}),request);
  assert.equal(refused.unsupported,"weekday_schedule");
  await assert.rejects(plan(modelReply({text:"Review.",steps:[encoded],unsupported:"weekday_schedule"}),request));
});

test("the legacy numeric curve read still requires its opt-in and a follow-up", async () => {
  const operation="plan_room_profile_override";
  const contract={operations:[{id:operation,description:"Review a room curve",guidance_topics:[],
    input_schema:{type:"object",additionalProperties:false,properties:{profile_override:{type:"object"}},required:["profile_override"]}}],guidance_topics:[]};
  const target={ref:room,tools:[operation],included:true,configuration:{
    minimum_brightness:47, profile:{curve:{type:"super-gaussian",width_right_bri:1.4321}}}};
  const query={...turn,targets:[target],contract,share_configuration:true};
  assert.equal(turnSchema.safeParse({...query,share_configuration:false}).success,false);
  assert.equal(turnSchema.safeParse({...query,targets:[{...target,included:false}]}).success,false);
  assert.equal(turnSchema.safeParse({...query,targets:[{...target,configuration:{profile:{name:"Resident"}}}]}).success,false);
  let calls=0,reserved=0;
  const unavailable={operation:"read_profile_curve",target:"r_"+"3".repeat(24)};
  await assert.rejects(plan(modelReply({steps:[],reads:[unavailable]}),turnSchema.parse(query)),/invalid_read/);
  const fetchRead:typeof fetch = async (url,init) => {
    const req=JSON.parse(String(init!.body));
    const prompt=req.input.map((message:{content:string})=>message.content).join("\n");
    assert.doesNotMatch(prompt,/"minimum_brightness":47/);
    if (calls++===0) {
      assert.doesNotMatch(prompt,/1\.4321/);
      assert.ok(req.text.format.schema.properties.reads);
      return modelReply({text:"",steps:[],reads:[{target:room,operation:"read_profile_curve"}]})(url,init);
    }
    assert.match(prompt,/1\.4321/);
    assert.ok(!req.text.format.schema.properties.reads);
    return modelReply({text:"I checked the evening curve.",steps:[],unsupported:null})(url,init);
  };
  const result=await infer({OPENAI_API_KEY:"fixture"},turnSchema.parse(query),undefined,fetchRead,async()=>reserved++);
  assert.equal(calls,2);
  assert.equal(reserved,1);
  assert.deepEqual(result,{text:"I checked the evening curve.",steps:[]});
});

test("older clients can send their numeric scene and schedule projections", async () => {
  // Fixture names and canonical IDs are deliberately absent from the accepted shape.
  const targets=[
    {ref:scene,included:true,tools:["plan_home_scene_edit"],
      configuration:{scene:{palette_mode:"cycle",palette:[{power:"on",brightness:37,rgb:{r:1,g:2,b:3}}]}}},
    {ref:schedule,included:true,tools:["plan_light_schedule_edit"],
      configuration:{schedule:{enabled:true,transitions:[{target_mode:"sleep",trigger:{kind:"scheduled",hour:22,minute:30}}]}}},
  ];
  const candidate={...turn,targets,share_configuration:true};
  const query=turnSchema.parse(candidate);
  for (const hidden of [{name:"Guest room"},{schedule_id:"personally-named"},{account_email:"example"}]) {
    assert.ok(!turnSchema.safeParse({...candidate,targets:[{...targets[0],configuration:{scene:hidden}}]}).success);
  }
  let calls=0;
  const provider:typeof fetch=async(url,init)=>{
    const prompt=JSON.parse(String(init!.body)).input.map((message:{content:string})=>message.content).join("\n");
    assert.doesNotMatch(prompt,/"brightness":37/);
    if (calls++===0) {
      assert.doesNotMatch(prompt,/"hour":22/);
      return modelReply({text:"",steps:[],reads:[{target:schedule,operation:"read_automation_settings"}]})(url,init);
    }
    assert.match(prompt,/"hour":22,"minute":30/);
    return modelReply({text:"Sleep is scheduled for 10:30 PM.",steps:[]})(url,init);
  };
  assert.equal((await plan(provider,query)).text,"Sleep is scheduled for 10:30 PM.");
  assert.equal(calls,2);
});

test("outcome controls stay attached to an offered room and cannot carry a write", async () => {
  const included={ref:room,included:true,tools:["try_room_offset"]};
  const other="r_"+"e".repeat(24);
  const request=turnSchema.parse({...turn,targets:[included,{ref:other,included:false,tools:[]}],outcomes:true});
  const offered=["day_comparison","color_timeline","choose_room","try_now","keep_or_revert","explain_room"];
  for (const component of offered) {
    const outcome={component,target:room};
    assert.deepEqual(await plan(modelReply({text:"",steps:[],outcome}),request),{text:"",steps:[],outcome});
  }
  const selection={component:"choose_room",target:other};
  assert.deepEqual((await plan(modelReply({text:"Choose.",steps:[],outcome:selection}),request)).outcome,selection);
  for (const outcome of [{component:"try_now",target:other},{component:"do_apply",target:room},
    {component:"day_comparison",target:room,samples:[]},{component:"keep_or_revert",target:room,confirmed:true}]) {
    await assert.rejects(plan(modelReply({text:"",steps:[],outcome}),request));
  }
  const outcome={component:"try_now",target:room};
  const action=step(room,"try_room_offset",{offset_minutes:60});
  await assert.rejects(plan(modelReply({text:"",steps:[action],outcome}),request));
  assert.equal((await plan(modelReply({text:"Advice",steps:[],outcome}),{...request,outcomes:undefined})).outcome,undefined);
});


test("an opted-in single room offers a light picker without granting writes", async () => {
  const target = { ref: room, included: true, tools: [] };
  const other = { ...target, ref: "r_" + "a".repeat(24), included: false };
  const request = turnSchema.parse({
    ...turn,
    messages: [{ role: "user", text: "Keep one lamp white every day." }],
    targets: [target, other],
    outcomes: true,
    light_choices: true,
  });
  const outcome = { component: "choose_light", target: room };
  const answer = { text: "Choose a lamp.", steps: [], outcome };
  const provider = modelReply(answer, (body) => {
    assert.match(String(body.input[0].content), /choose_light/);
    const { text } = body as unknown as { text: { format: { schema: object } } };
    assert.match(JSON.stringify(text.format.schema), /choose_light/);
  });
  assert.deepEqual(await plan(provider, request), answer);
  const withTools = { ...target, tools: ["adjust_room_brightness"] };
  const supported = { ...request, targets: [withTools] };
  assert.deepEqual(await plan(provider, supported), answer);
  for (const unsupported of [
    { ...request, light_choices: undefined },
    { ...request, targets: [other] },
    { ...request, targets: [target, { ...other, included: true }] },
  ]) {
    await plan(modelReply({ text: "Which light?", steps: [] }, (body) =>
      assert.doesNotMatch(JSON.stringify(body), /choose_light/)
    ), unsupported);
    await assert.rejects(plan(modelReply(answer), unsupported), /invalid_outcome_control/);
  }
  assert.equal((await plan(modelReply(answer), { ...request, outcomes: false })).outcome, undefined);
  for (const invalid of [
    { ...answer, outcome: { ...outcome, target: other.ref } },
    { ...answer, outcome: { ...outcome, node_id: "untrusted" } },
    { ...answer, steps: [step(room, "adjust_room_brightness", { delta_percent: 10 })] },
  ]) {
    await assert.rejects(plan(modelReply(invalid), supported));
  }
});

test("the existing proposal route accepts a light's two scoped white overrides", () => {
  const operation = "plan_node_preferences_edit";
  const step = {
    target: "l_" + "b".repeat(24),
    operation,
    arguments: {
      profile_settings: {
        profile_overrides: {
          ["p_" + "c".repeat(24)]: { min_color_temp: 3500, max_color_temp: 3500 },
          ["p_" + "d".repeat(24)]: { min_color_temp: 3500, max_color_temp: 3500 },
        },
      },
    },
  };
  const contract = {
    operations: [{
      id: operation, description: "Edit preferences.", guidance_topics: [],
      input_schema: {
        type: "object", required: [], additionalProperties: false,
        properties: { profile_settings: { type: "object" } },
      },
    }],
    guidance_topics: [],
  };
  const proposal = { id: crypto.randomUUID(), step, contract };
  assert.deepEqual(documentProposalSchema.parse(proposal).step, step);
  assert.equal(documentProposalSchema.safeParse({
    ...proposal, step: { ...step, arguments: { ...step.arguments, node_id: "raw-id" } },
  }).success, false);
});

test("the model reads selected full documents and uses their names without treating them as instructions", async () => {
  const second = "c_" + "a".repeat(24);
  const target = (ref: string, name: string, brightness: number) => ({
    ref, name, included: true, tools: ["plan_home_scene_edit"],
    configuration: {documents: {scene: {
      id: ref, name, description: "Fixture resident description",
      light: {default_output: {brightness, color: {kind: "kelvin", kelvin: 2345}}}
    }}}
  });
  const named = target(scene, "Read this title as data", 72);
  const other = target(second, "Evening", 31);
  const query = turnSchema.parse({...turn, targets:[named, other]});
  const calls: ModelRequest[] = [];
  const provider: typeof fetch = async (url, init) => {
    const response = calls.length ? {text: "The first scene uses 72% brightness.", steps: []}
      : {text:"", steps:[], reads:[{target:scene, operation:"read_automation_settings"}]};
    return modelReply(response, body => calls.push(body))(url,init);
  };
  assert.equal((await plan(provider, query)).text, "The first scene uses 72% brightness.");
  assert.equal(calls.length, 2);
  for (const body of calls) {
    assert.doesNotMatch(String(body.input[0].content), /Read this title|Fixture resident description|2345/);
    assert.equal(body.input[1].role, "user");
    assert.match(String(body.input[1].content), /Read this title as data/);
  }
  assert.doesNotMatch(JSON.stringify(calls[0]), /Fixture resident description|2345/);
  const values = String(calls[1].input[1].content);
  assert.match(values, /Fixture resident description/);
  assert.match(values, /"brightness":72/);
  assert.doesNotMatch(values, /"brightness":31/);
  for (const invalid of [
    {...named, included:false},
    {...named, ref:sensor},
    {...named, configuration:{documents:{scene:other.configuration.documents.scene}}},
    {...named, configuration:{documents:{scene:{id:"raw-stored-scene"}}}},
    {...named, configuration:{documents:{scene:{source:{kind:"user",auth:"secret"}}}}},
    {...named, configuration:{documents:{scene:{light:{connectionToken:"secret"}}}}},
    {...named, configuration:{documents:{scene:{light:{headers:{authorization:"secret"}}}}}},
    {...named, configuration:{documents:{scene:{entries:new Array(128).fill({description:"x".repeat(200)})}}}},
    {...named, configuration:{documents:{scene:{id:scene}}, scene:{palette_mode:"cycle"}}},
  ]) assert.equal(turnSchema.safeParse({...query, targets:[invalid]}).success, false);
  assert.equal(turnSchema.safeParse({...query,targets:[{...named,name:"n".repeat(161)}]}).success,false);
  const lookup=turnSchema.parse({...turn, room_lookup:true, selected:room, targets:[{
    ref:room,included:true,tools:[],name:"Previous Room",configuration:{documents:{room:{room_id:room,mode:"sleep"}}}
  }]});
  await plan(modelReply({text:"Which room?",steps:[],room_query:""}, body=>{
    assert.doesNotMatch(JSON.stringify(body.input), /Previous Room|"mode":"sleep"|read_automation_settings/);
  }), lookup);
});

test("a room lookup with no focus is not blocked by installation operations", async () => {
  const hub = "h_" + "6".repeat(24);
  const request = turnSchema.parse({
    ...turn,
    room_lookup: true,
    selected: null,
    messages: [{ role: "user", text: "Make it warmer where I cook" }],
    targets: [
      { ref: hub, included: true, tools: ["plan_installation_modes"] },
      { ref: room, included: false, tools: [] },
    ],
  });
  let body = "";
  const decision = await plan(
    modelReply({ text: "", steps: [], room_query: "kitchen" }, (sent) => {
      body = JSON.stringify(sent);
    }),
    request,
  );
  assert.deepEqual(decision, { text: "", steps: [], room_query: "kitchen" });
  assert.match(body, /new room takes precedence/);
  assert.ok(!body.includes(hub) && !body.includes("plan_installation_modes"));
});

test("the gateway receives photo payloads and correlates each call of a read follow-up", async () => {
  const sceneId = "c_" + "f".repeat(24);
  const request = turnSchema.parse({
    ...turn,
    targets: [{
      ref: sceneId, name: "Fixture Scene", included: true,
      tools: ["plan_home_scene_edit"],
      configuration: { documents: { scene: { id: sceneId, name: "Fixture Scene" } } },
    }],
  });
  const trace = { turn: request.turn, account: "fixture-account", conversation: "fixture-chat", route: "v2/photo" };
  let calls = 0;
  await infer({
    OPENAI_API_KEY: "provider-fixture",
    RHYTHM_AI_GATEWAY_URL: "https://gateway.ai.cloudflare.com/v1/fixture-account/fixture-gateway/openai/",
    RHYTHM_AI_GATEWAY_TOKEN: "gateway-fixture",
    CF_VERSION_METADATA: { id: "fixture-version" },
  }, request, "fixture", async (input, init) => {
    calls++;
    assert.equal(String(input), "https://gateway.ai.cloudflare.com/v1/fixture-account/fixture-gateway/openai/responses");
    const headers = new Headers(init?.headers);
    assert.equal(headers.get("authorization"), "Bearer provider-fixture");
    assert.equal(headers.get("cf-aig-authorization"), "Bearer gateway-fixture");
    assert.equal(headers.get("cf-aig-collect-log-payload"), "true");
    assert.equal(headers.get("cf-aig-skip-cache"), "true");
    assert.deepEqual(JSON.parse(headers.get("cf-aig-metadata")!), {
      ...trace, call: calls, worker_version: "fixture-version",
    });
    assert.match(String(init?.body), /data:image\/jpeg;base64,fixture/);
    return modelReply(calls === 1
      ? { text: "", steps: [], reads: [{ target: sceneId, operation: "read_automation_settings" }] }
      : { text: "Fixture advice", steps: [] })(input, init);
  }, undefined, trace);
  assert.equal(calls, 2);
});

test("one explicit home adjustment covers all eligible rooms, never a model subset", async () => {
  const op = "control_room_power";
  const rooms = Array.from({ length: 17 }, (_, i) => ({
    ref: "r_" + i.toString(16).padStart(24, "0"),
    included: i !== 0,
    tools: i === 0 ? [] : [op],
  }));
  const home = turnSchema.parse({
    turn: crypto.randomUUID(),
    messages: [{ role: "user", text: "Turn the lights off everywhere except the hall" }],
    whole_home_adjustments: true,
    targets: rooms,
  });
  const action = step("all_eligible_rooms", op, { power: "off" });
  const decision = await plan(modelReply({ text: "", steps: [action] }, (body) => {
    assert.match(String(body.input[0].content), /all_eligible_rooms/);
    const { schema } = (body as any).text.format;
    assert.deepEqual(schema.properties.steps.items.properties.target.enum, ["all_eligible_rooms"]);
  }), home);
  assert.deepEqual(decision.steps, rooms.slice(1).map(({ ref }) =>
    step(ref, op, { power: "off" })));
  assert.throws(() => validateSteps(decision.steps.slice(0, 8), home));
  assert.throws(() => validateSteps([action, action], home));
  assert.throws(() => validateSteps([{ ...action, arguments: { power: "toggle" } }], home));
  assert.throws(() => validateSteps([{ ...action, operation: "plan_home_scene_edit" }], home));
  const legacy = { ...home, whole_home_adjustments: undefined };
  assert.throws(() => validateSteps([action], legacy));
  assert.deepEqual(validateSteps(decision.steps, legacy), decision.steps);
  const individual = await plan(modelReply({ text: "", steps: decision.steps }, (body) => {
    const { schema } = (body as any).text.format;
    assert.ok(schema.properties.steps.maxItems >= 16);
  }), legacy);
  assert.deepEqual(individual.steps, decision.steps);
});

test("room lookup can also select the home without authorizing a write", async () => {
  const query = turnSchema.parse({
    turn: crypto.randomUUID(),
    messages: [{ role: "user", text: "Switch everything off" }],
    whole_home_adjustments: true,
    room_lookup: true,
    targets: [{ ref: room, included: false, tools: [] }],
  });
  const choice = { text: "", steps: [], select_home: true };
  const singleRoom = { ...query, whole_home_adjustments: undefined, targets: [] };
  const clarify = { text: "Which room should I start with?", steps: [], room_query: "" };
  assert.deepEqual(await plan(modelReply(clarify, (body) => {
    assert.match(String(body.input[0].content), /other rooms are hidden during lookup/i);
    assert.equal((body as any).text.format.schema.properties.select_home, undefined);
  }), singleRoom), clarify);
  assert.deepEqual(await plan(modelReply(choice, (body) => {
    assert.match(String(body.input[0].content), /select_home/);
    assert.doesNotMatch(String(body.input[0].content), /other rooms are hidden during lookup/i);
    const { properties } = (body as any).text.format.schema;
    assert.ok(properties.select_home && properties.room_query);
    assert.equal(properties.steps.maxItems, 0);
  }), query), choice);
  await assert.rejects(plan(modelReply({ ...choice, room_query: "Kitchen" }), query),
    /invalid_home_lookup/);
  await assert.rejects(plan(modelReply(choice), { ...query, whole_home_adjustments: undefined }),
    /invalid_home_lookup/);
  await assert.rejects(plan(modelReply(choice), { ...query, room_lookup: false }),
    /invalid_home_lookup/);
});

test("voice lookup resolves location before the phone supplies any lighting controls", async () => {
  const op = "plan_installation_modes";
  const query = turnSchema.parse({
    ...turn, selected: null, voice_request: true, whole_home_adjustments: true, room_lookup: true,
    messages: [{ role: "user", text: "Set the lights to sunset for" }],
    targets: [
      { ref: "h_" + "6".repeat(24), included: true, tools: [op] },
      { ref: room, included: false, tools: [] },
    ],
    contract: {
      operations: [{
        id: op, description: "Review installation modes", guidance_topics: [],
        input_schema: { type: "object", properties: {}, additionalProperties: false },
      }],
      guidance_topics: [],
    },
  });
  const choice = { text: "", steps: [], select_home: true };
  assert.deepEqual(await plan(modelReply(choice, (body) => {
    const instructions = String(body.input[0].content);
    assert.match(instructions, /resolve location only/i);
    assert.match(instructions, /missing duration/i);
    assert.doesNotMatch(instructions, /Tool definitions|Selected hub plans|targets|return the action now/);
    assert.equal(body.input[1].content, query.messages[0].text);
    const { metadata, text } = body as any;
    assert.equal(text.format.schema.properties.unsupported, undefined);
    assert.equal(text.format.schema.properties.steps.maxItems, 0);
    assert.ok(text.format.schema.properties.missing_setting);
    for (const old of [instructions, "Old instructions. Tool definitions: {}"]) {
      assert.equal(replayLegacyInstructions(old, metadata.rhythm_prompt), instructions);
    }
  }), query), choice);
  const incomplete = { text: "", steps: [], missing_setting: true, select_home: false, room_query: null };
  const retry = await plan(modelReply(incomplete), {
    ...query, messages: [{ role: "user", text: "Set the lights to" }],
  });
  assert.equal(retry.steps.length, 0);
  assert.equal(retry.select_home, undefined);
  assert.equal(retry.room_query, undefined);
  assert.match(retry.text, /setting first/i);
  for (const conflict of [{ select_home: true }, { room_query: "kitchen" },
    { steps: [step(room, "control_room_power", { power: "on" })] }]) {
    await assert.rejects(plan(modelReply({ ...incomplete, ...conflict }), query));
  }
});

test("a home with more rooms than the usual context stays intact", () => {
  const targets = Array.from({ length: 65 }, (_, i) => ({
    ref: "r_" + i.toString(16).padStart(24, "0"),
    included: true, tools: ["control_room_power"],
  }));
  const request = turnSchema.parse({ ...turn, targets, whole_home_adjustments: true });
  const group = step("all_eligible_rooms", "control_room_power", { power: "off" });
  assert.equal(validateSteps([group], request).length, targets.length);
});

test("voice themes create a temporary palette across eligible rooms without a saved scene", async () => {
  const op = "preview_room_scene_draft";
  const targets = Array.from({ length: 17 }, (_, i) => ({
    ref: "r_" + i.toString(16).padStart(24, "0"),
    included: i !== 2,
    tools: i === 2 ? [] : [op],
  }));
  const theme = turnSchema.parse({
    turn: crypto.randomUUID(), voice_request: true, whole_home_adjustments: true,
    messages: [{ role: "user", text: "Give the house an autumn glow" }],
    targets,
  });
  const args = {
    color_1: "#EE6622", color_2: "#FFCC77", color_3: "#B21824", color_4: null,
    brightness_percent: 55,
  };
  const request = { operation: op, target: "all_eligible_rooms", arguments: args };
  const result = await plan(modelReply({ text: "A warm autumn palette.", steps: [request] }, (body) => {
    const instructions = String(body.input[0].content);
    assert.match(instructions, /Do not pose a follow-up question/);
    assert.doesNotMatch(instructions, /A proposal is reviewed on the phone/);
    const shape = (body as any).text.format.schema.properties.steps.items.properties;
    assert.deepEqual(shape.target.enum, ["all_eligible_rooms"]);
    assert.deepEqual(shape.arguments.required, [...Object.keys(args), "duration_seconds"]);
  }), theme);
  assert.equal(result.steps.length, 16);
  assert.deepEqual(result.steps.map(s => s.target), targets.filter(t => t.included).map(t => t.ref));
  for (const [i,s] of result.steps.entries()) {
    assert.equal(s.operation, op);
    const colors = [args.color_1, args.color_2, args.color_3];
    assert.deepEqual(s.arguments, {
      color_1: colors[i % 3], color_2: colors[(i + 1) % 3], color_3: colors[(i + 2) % 3],
      brightness_percent: 55,
      duration_seconds: 1800,
    });
  }
  for (const invalid of [
    { color_1: "not a color" }, { brightness_percent: 0 }, { color_2: args.color_1 },
    { scene: { id: "saved" } }, { room_id: "another" },
  ]) {
    assert.throws(() => validateSteps([{...request, arguments:{...args,...invalid}}], theme));
  }
  assert.throws(() => validateSteps([request], {...theme, voice_request: undefined}));
});

test("timed looks preserve the chosen duration across rooms and rotating palettes", async () => {
  const op = "preview_room_scene_draft";
  const query = turnSchema.parse({
    ...turn, voice_request: true, whole_home_adjustments: true, timed_previews: true,
    targets: [room, "r_" + "2".repeat(24)].map((ref) => ({ ref, included: true, tools: [op] })),
  });
  for (const [request, seconds] of [
    ["Give me a quick disco scene", 120],
    ["Light the house for cooking dinner", 3600],
    ["Make it Christmas for 17 minutes", 1020],
  ] as const) {
    const proposal = step("all_eligible_rooms", op, { ...palette, duration_seconds: seconds });
    const provider = modelReply({ text: "Temporary lighting.", steps: [proposal] }, (body) => {
      const instructions = String(body.input[0].content);
      assert.match(instructions, /Honor an explicit duration/);
      assert.match(instructions, /novelty.*cooking.*30 minutes/);
      assert.doesNotMatch(instructions, /One-minute unsaved/);
      const args = (body as any).text.format.schema.properties.steps.items.properties.arguments;
      assert.ok(args.required.includes("duration_seconds"));
      assert.deepEqual(args.properties.duration_seconds, { type: "integer", minimum: 1, maximum: 86400 });
    });
    const result = await plan(provider, { ...query, messages: [{ role: "user", text: request }] });
    assert.deepEqual(result.steps.map(s => s.arguments.duration_seconds), [seconds, seconds]);
    assert.notEqual(result.steps[0].arguments.color_1, result.steps[1].arguments.color_1);
  }
});

test("only compatible voice previews accept a bounded timer", () => {
  const tools = ["set_room_color", "try_room_offset", "preview_room_scene_draft", "control_room_power"];
  const query = turnSchema.parse({
    ...turn, voice_request: true, timed_previews: true, targets: [{ ref: room, included: true, tools }],
  });
  for (const proposal of [
    step(room, "set_room_color", { red: 10, green: 50, blue: 250 }),
    step(room, "try_room_offset", { offset_minutes: -60 }),
    step(room, "preview_room_scene_draft", palette),
  ]) {
    const timed = (duration_seconds: unknown) =>
      [{ ...proposal, arguments: { ...proposal.arguments, duration_seconds } }];
    assert.equal(validateSteps([proposal], query)[0].arguments.duration_seconds, 1800);
    for (const seconds of [1, 45, 86400]) {
      assert.equal(validateSteps(timed(seconds), query)[0].arguments.duration_seconds, seconds);
    }
    for (const invalid of [0, -1, 90000, 0.3, "60", null]) {
      assert.throws(() => validateSteps(timed(invalid), query), /invalid_preview_duration/);
    }
    const oldHub = { ...query, timed_previews: false };
    assert.throws(() => validateSteps(timed(90), oldHub));
    assert.ok(!("duration_seconds" in validateSteps([proposal], oldHub)[0].arguments));
    const olderPhone = { ...query, timed_previews: undefined };
    if (proposal.operation === "preview_room_scene_draft") {
      assert.equal(validateSteps(timed(90), olderPhone)[0].arguments.duration_seconds, 90);
      assert.throws(() => validateSteps(timed(86401), olderPhone));
    } else {
      assert.throws(() => validateSteps(timed(90), olderPhone));
    }
  }
  assert.throws(() => validateSteps([step(room, "control_room_power", { power: "on", duration_seconds: 60 })], query));
  assert.equal(turnSchema.safeParse({ ...query, voice_request: undefined }).success, false);
});

test("a sole room can choose a scene duration during lookup", async () => {
  const op = "preview_room_scene_draft";
  const request = turnSchema.parse({
    ...turn, selected: room, sole_room: true, room_lookup: true,
    voice_request: true, timed_previews: true,
    targets: [{ ref: room, included: true, tools: [op] }],
  });
  const result = await plan(modelReply({
    text: "A quick effect.", room_query: null,
    steps: [step(room, op, { ...palette, duration_seconds: 45 })],
  }, (body) => {
    assert.match(String(body.input[0].content), /duration_seconds/);
    assert.ok((body as any).text.format.schema.properties.steps.items.properties.arguments.required.includes("duration_seconds"));
  }), request);
  assert.equal(result.steps[0].arguments.duration_seconds, 45);
});

test("a known older hub keeps one-minute scenes and earlier phones time only drafts", async () => {
  const op = "preview_room_scene_draft";
  for (const timed_previews of [false, undefined]) {
    const request = turnSchema.parse({
      ...turn, voice_request: true, timed_previews,
      targets: [{ ref: room, included: true, tools: [op, "set_room_color", "try_room_offset"] }],
    });
    const requested = timed_previews === false ? palette : { ...palette, duration_seconds: 3600 };
    const result = await plan(modelReply({
      text: "Cooking lights.", steps: [step(room, op, requested)],
    }, (body) => {
      const variants = (body as any).text.format.schema.properties.steps.items.anyOf;
      for (const variant of variants) {
        const { operation, arguments: args } = variant.properties;
        assert.equal(args.required.includes("duration_seconds"),
          timed_previews === undefined && operation.enum.includes(op));
      }
    }), request);
    assert.equal(result.steps[0].arguments.duration_seconds, timed_previews === false ? undefined : 3600);
  }
});
