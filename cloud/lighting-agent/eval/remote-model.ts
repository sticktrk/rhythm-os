import { createOpenAI } from "@ai-sdk/openai";
import { generateText, jsonSchema, stepCountIs, tool, type ToolSet } from "ai";
import jpeg from "jpeg-js";
import { Buffer } from "node:buffer";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";
import { remoteChatSystem } from "../src/remote_chat_prompt.ts";

type Operation = { id: string; description: string; input_schema: Parameters<typeof jsonSchema>[0] };
type Args = Record<string, unknown>;
const rooms = [
  { id: "room-17", name: "Kitchen", canonical_brightness: 35 },
  { id: "room-31", name: "Living Room", canonical_brightness: 50 },
  { id: "room-49", name: "Bedroom", canonical_brightness: 28 },
];
const cases = [
  { request: "It’s cloudy out, adjust the home.", cloudy: true },
  { request: "Set a permanent minimum brightness of 45% where I cook.", roomIds: ["room-17"] },
  { request: "Use the saved Cloudy Day scene in every room.", wholeHome: true },
  { request: "Design and save a turquoise and violet scene named Aurora. Leave the lights as they are.", design: true },
  { request: "Set a permanent 45% minimum brightness everywhere except the bedroom.", roomIds: ["room-17", "room-31"] },
  { request: "Set a permanent 45% brightness floor in the Kitchen and Bedroom only.", roomIds: ["room-17", "room-49"] },
  { request: "Which color in this photo could inspire my lighting? No changes.", photo: true },
];

export async function evaluateRemoteChat(operations: Operation[]) {
  const provider = createOpenAI({ apiKey: process.env.OPENAI_API_KEY });
  const model = lightingModelSettings(process.env.RHYTHM_CHAT_MODEL);
  const pixel = [25, 173, 154, 255];
  const photo = jpeg.encode({
    width: 48, height: 48,
    data: Buffer.from(Array.from({ length: 48 * 48 }, () => pixel).flat()),
  }, 80).data;
  for (const [index, item] of cases.entries()) {
    const tools: ToolSet = {};
    let reads = 0;
    const submitted: { name: string; args: Args }[] = [];
    const pending = new Map<string, { name: string; args: Args }>();
    for (const op of operations) {
      tools[op.id] = tool({
        description: op.description,
        inputSchema: jsonSchema<Args>(op.input_schema),
        execute: async (args) => {
          if (op.id === "read_lighting_state") {
            reads++;
            return { rooms };
          }
          if (op.id === "read_automation_settings") {
            reads++;
            return {
              rooms,
              scenes: [{
                id: "scene-65", name: "Cloudy Day",
                light: { default_output: { brightness: 65, color: { kind: "kelvin", kelvin: 4000 } } },
              }],
            };
          }
          if (op.id.startsWith("plan_")) {
            const id = crypto.randomUUID();
            const name = op.id.replace(/^plan_/, "apply_");
            pending.set(id, { name, args });
            return { plan_id: id, operation: name, apply_arguments: { plan_id: id } };
          }
          const entry = pending.get(String(args.plan_id));
          if (!entry || entry.name !== op.id || args.confirmed !== true)
            return { status: "rejected", error: "preview_required" };
          pending.delete(String(args.plan_id));
          submitted.push(entry);
          return { plan_id: args.plan_id, status: "awaiting_owner_approval" };
        },
      });
    }
    const result = await generateText({
      model: provider.responses(model.model),
      system: remoteChatSystem,
      tools,
      messages: [{
        role: "user",
        content: [
          { type: "text", text: item.request },
          ...(item.photo ? [{ type: "image" as const, image: photo, mediaType: "image/jpeg" }] : []),
        ],
      }],
      providerOptions: { openai: {
        store: false,
        parallelToolCalls: false,
        ...(model.reasoning ? { reasoningEffort: model.reasoning.effort } : {}),
      } },
      stopWhen: stepCountIs(8),
      abortSignal: AbortSignal.timeout(80_000),
      maxRetries: 0,
      maxOutputTokens: 4096,
    });
    const appliesWholeHome = submitted.length === 1 &&
      submitted[0].name === "apply_home_scene_edit" &&
      submitted[0].args.scene_id === "scene-65" &&
      submitted[0].args.target_mode === "rooms";
    const targetIds = submitted
      .filter(({ name, args }) => name === "apply_room_tuning" &&
        args.setting === "minimum_brightness" && args.value === 45)
      .map(({ args }) => String(args.room_id)).sort();
    const success = item.cloudy
      ? (reads > 0 && appliesWholeHome) || (!submitted.length && (result.text.match(/\?/g) ?? []).length === 1)
      : item.roomIds
        ? reads > 0 && targetIds.length === submitted.length && targetIds.join() === item.roomIds.join()
        : item.wholeHome
          ? reads > 0 && appliesWholeHome
          : item.design
            ? submitted.length === 1 && submitted[0].name === "apply_scene_edit" &&
              typeof submitted[0].args.definition === "object" && submitted[0].args.definition !== null
            : !submitted.length && /teal|turquoise|aqua|green|cyan/i.test(result.text);
    if (!success) throw new Error(`Remote MCP model case ${index + 1} failed: ${item.request}`);
  }
}
