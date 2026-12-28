import { lightingTools } from "../../../tools/app/supabase/functions/customer-assistant/lighting_tools.ts";
import type { Contract } from "./contract.ts";
import { outcomeSettings, tuningSettings } from "./surface.ts";

// Only a phone that advertises the temporary scene operation can turn a
// small validated palette into a hub scene. The model never writes a scene ID.
export const scenePreview = "preview_room_scene_draft";
export const previewDuration = { type: "integer", minimum: 1, maximum: 86400 } as const;
export const timedPreview = (id: string) =>
  id === scenePreview || id === "set_room_color" || id === "try_room_offset";
export const temporaryOperation = (id: string) =>
  id === scenePreview || Object.hasOwn(lightingTools, id);

type Shape = Record<string, unknown>;
const object = (properties: Record<string, Shape | boolean>) => ({
  type: "object",
  additionalProperties: false,
  properties,
  required: Object.keys(properties),
});
const nullable = (s: Shape) => ({ anyOf: [s, { type: "null" }] });
const string = { type: "string" };
const number = { type: "number" };
const choice = (values: string[]) => ({ type: "string", enum: values });

// Strict Structured Outputs requires every declared property. For a sparse hub
// document, encode only present keys as typed entries. The phone and the hub see
// the usual JSON document, including explicit null and empty objects or arrays.
const document = object({
  fields: {
    type: "array",
    items: object({ key: string, value: { $ref: "#/$defs/value" } }),
  },
});
const definitions = {
  document,
  value: {
    anyOf: [
      string,
      number,
      { type: "boolean" },
      { type: "null" },
      { $ref: "#/$defs/document" },
      { type: "array", items: { $ref: "#/$defs/value" } },
    ],
  },
};
export function decodeFields(value: unknown, depth = 0): unknown {
  if (depth > 24) throw new Error("invalid_document");
  if (Array.isArray(value)) return value.map((x) => decodeFields(x, depth + 1));
  if (value === null || typeof value !== "object") return value;
  if (
    !("fields" in value) ||
    Object.keys(value).length !== 1 ||
    !Array.isArray(value.fields)
  )
    throw new Error("invalid_document");
  const result: Record<string, unknown> = Object.create(null);
  for (const entry of value.fields) {
    if (
      !entry ||
      typeof entry !== "object" ||
      Object.keys(entry).length !== 2 ||
      typeof entry.key !== "string" ||
      !Object.hasOwn(entry, "value") ||
      Object.hasOwn(result, entry.key)
    )
      throw new Error("invalid_document");
    result[entry.key] = decodeFields(entry.value, depth + 1);
  }
  return result;
}

export const unsupportedFeatures = [
  "weekday_schedule",
  "seasonal_schedule",
  "motion_time_window",
  "button_press_count",
  "per_lamp_brightness_correction",
  "create_profile",
  "location_change",
  "scene_hold_duration",
] as const;

export function replyFormat(options: {
  draft: boolean;
  voice?: boolean;
  surfaces: boolean;
  outcomes: boolean;
  lightChoices?: boolean;
  wholeHome?: boolean;
  timedPreviews?: boolean;
  timedScenesOnly?: boolean;
  lookup: boolean;
  homeLookup?: boolean;
  targets: { ref: string; tools: string[] }[];
  contract?: Contract;
  reads?: { target: string; operation: string }[];
}) {
  const paletteFields = {
    color_1: string,
    color_2: string,
    color_3: nullable(string),
    color_4: nullable(string),
    brightness_percent: { type: "integer", minimum: 1, maximum: 100 },
  };
  if (options.draft)
    return {
      type: "json_schema",
      name: "scene_design",
      strict: true,
      schema: object({ text: string, palette: nullable(object(paletteFields)) }),
    };
  const variants: Shape[] = [];
  const advertised = new Set(options.contract?.operations.map((op) => op.id));
  const dynamic = [...advertised].filter((id) =>
    options.targets.some((t) => t.tools.includes(id)),
  );
  if (dynamic.length)
    variants.push(
      object({
        operation: choice(dynamic),
        target: choice(
          options.targets
            .filter((t) => t.tools.some((op) => advertised.has(op)))
            .map((t) => t.ref),
        ),
        document: { $ref: "#/$defs/document" },
      }),
    );
  for (const id of new Set(options.targets.flatMap((t) => t.tools))) {
    const targets = options.targets
      .filter((t) => t.tools.includes(id))
      .map((t) => t.ref);
    const descriptor = Object.hasOwn(lightingTools, id)
      ? lightingTools[id as keyof typeof lightingTools]
      : undefined;
    let args: Shape;
    if (advertised.has(id)) {
      continue;
    } else if (id === scenePreview || descriptor) {
      args = object({
        ...(descriptor?.fields ?? paletteFields),
        ...((options.timedPreviews && timedPreview(id)) || (options.timedScenesOnly && id === scenePreview)
          ? { duration_seconds: previewDuration } : {}),
      });
    } else if (id === "plan_home_scene_edit") args = object({});
    else if (id === "plan_light_schedule_edit")
      args = object({
        transition: choice(["only", "all", "day", "sleep"]),
        delta_minutes: { type: "integer", minimum: -720, maximum: 720 },
      });
    else if (["start_motion_walk", "plan_motion_target"].includes(id))
      args = object({ room: string });
    else continue;
    variants.push(
      object({
        operation: choice([id]),
        target: choice(temporaryOperation(id) && options.wholeHome ? ["all_eligible_rooms"] : targets),
        arguments: args,
      }),
    );
  }
  const properties: Record<string, Shape> = {
    text: string,
    steps: variants.length
      ? {
          type: "array",
          maxItems: options.targets.length,
          items: variants.length === 1 ? variants[0] : { anyOf: variants },
        }
      : { type: "array", maxItems: 0, items: string },
  };
  if (options.reads?.length)
    properties.reads = {
      type: "array",
      maxItems: 4,
      items: object({
        target: choice([...new Set(options.reads.map((r) => r.target))]),
        operation: choice([...new Set(options.reads.map((r) => r.operation))]),
      }),
    };
  if (options.outcomes)
    properties.outcome = nullable(
      object({
        component: choice(outcomeSettings.filter((name) =>
          name !== "choose_light" || options.lightChoices
        )),
        target: string,
      }),
    );
  if (options.lookup) properties.room_query = nullable(string);
  if (options.homeLookup) properties.select_home = { type: "boolean" };
  if (options.voice) properties.missing_setting = { type: "boolean" };
  if (options.surfaces)
    properties.surface = nullable(
      object({
        component: choice(["room_tuning"]),
        target: string,
        setting: choice([...tuningSettings]),
        value: nullable(number),
      }),
    );
  if (options.contract)
    properties.unsupported = nullable(choice([...unsupportedFeatures]));
  return {
    type: "json_schema",
    name: "lighting_decision",
    strict: true,
    schema: {
      ...object(properties),
      ...(advertised.size ? { $defs: definitions } : {}),
    },
  };
}
