import { z } from "zod";
import catalog from "./control-catalog.json" with { type: "json" };

const n = z.number().finite().optional(),
  flag = z.boolean().optional();
const rgb = z.strictObject({ r: n, g: n, b: n });
const color = z.strictObject({
  rgb: rgb.optional(),
  xy: z.strictObject({ x: n, y: n }).optional(),
});
const curve = z.strictObject({
  type: z
    .enum(["super-gaussian", "palette", "constant", "inherit-active"])
    .optional(),
  width_left_bri: n,
  width_right_bri: n,
  width_left_cct: n,
  width_right_cct: n,
  shape_p: n,
  brightness: n,
  color_temp: n,
  direct_color: color.nullable().optional(),
  keyframes: z
    .array(z.strictObject({ hour: n, r: n, g: n, b: n }))
    .max(64)
    .optional(),
});
const timerValue = z.number().int().nonnegative().max(0xffffffff);
const timer = z.discriminatedUnion("mode", [
  z.strictObject({ mode: z.literal("auto") }),
  z.strictObject({ mode: z.literal("fixed"), value: timerValue }),
  z.strictObject({
    mode: z.literal("scheduled"),
    breakpoints: z
      .array(
        z.strictObject({
          hour: z.number().min(0).max(24),
          value: timerValue,
        }),
      )
      .max(128),
  }),
]);
const profile = z.strictObject({
  min_brightness: n,
  max_brightness: n,
  min_color_temp: n,
  max_color_temp: n,
  max_dim_steps: n,
  fade_ms: timer.optional(),
  motion_timeout_secs: timer.optional(),
  rhythm_interval_secs: timer.optional(),
  curve: curve.optional(),
});
const mode = z.enum(["day", "sleep"]).optional();
const trigger = z.strictObject({
  kind: z.enum(["scheduled", "solar", "manual"]).optional(),
  event: z
    .enum([
      "sunrise",
      "sunset",
      "civil_twilight",
      "nautical_twilight",
      "astronomical_twilight",
    ])
    .optional(),
  hour: z.number().int().min(0).max(23).optional(),
  minute: z.number().int().min(0).max(59).optional(),
  offset_minutes: n,
});
const schedule = z.strictObject({
  enabled: flag,
  active_mode: mode,
  transitions: z
    .array(
      z.strictObject({
        enabled: flag,
        trigger_enabled: flag,
        mode,
        target_mode: mode,
        trigger: trigger.optional(),
      }),
    )
    .max(128)
    .optional(),
});
const scene = z.strictObject({
  palette_mode: z.enum(["spread", "cycle", "shuffle"]).optional(),
  palette: z
    .array(
      z.strictObject({
        power: z.union([z.boolean(), z.enum(["on", "off"])]).optional(),
        brightness: n,
        kelvin: n,
        rgb: rgb.optional(),
      }),
    )
    .max(128)
    .optional(),
});
const explanation = z.strictObject({
  output_rule: z.enum([
    "temporary_trial",
    "whole_home_scene",
    "active_profile",
    "mood_scene",
    "mood_profile",
    "low_glow",
    "hard_off",
    "warning_profile",
    "wake_profile",
  ]),
  automation_suppressed_by: z
    .array(
      z.enum([
        "light_breaker_off",
        "integration_ownership",
        "room_disabled",
        "adaptation_paused",
        "whole_home_scene_hold",
      ]),
    )
    .max(5),
});
const legacyConfiguration = z.strictObject({
  explanation: explanation.optional(),
  schedule: schedule.optional(),
  scene: scene.optional(),
  minimum_brightness: n,
  maximum_brightness: n,
  has_evening_brightness_ramp: flag,
  light_breaker_enabled: flag,
  profile_override: profile.nullable().optional(),
  profile: profile.optional(),
});
const sourcesByKind: Record<string, readonly string[]> = {
  r: [
    "room",
    "preferences",
    "profile",
    "profile_override",
    "scene",
    "schedule",
    "mode_defaults",
    "transitions",
    "lights",
    "bindings",
  ],
  h: ["modes", "transitions"],
  c: ["scene"],
  s: ["schedule"],
  b: ["binding"],
  p: ["profile"],
  l: ["device", "preferences"],
  m: ["device", "preferences"],
};
const opaqueId = /^[rscmdhblpx]_[0-9a-f]{24}$/;
const lightingFields = new Set(catalog["x-lighting-document-fields"]);
const idMaps = new Set([
  "profile_overrides",
  "mood_scene_device_slots",
  "light_schedule_overrides",
  "transitions",
]);
function lightingRecord(source: string, record: unknown): boolean {
  if (record == null || typeof record !== "object") return false;
  let count = 0;
  function valid(value: unknown, key: string, depth: number): boolean {
    if (++count > 8192 || depth > 17) return false;
    if (value === null) return true;
    if (key === "id" || key.endsWith("_id"))
      return typeof value === "string" && opaqueId.test(value);
    if (typeof value === "number") return Number.isFinite(value);
    if (typeof value === "string") return value.length <= 4096;
    if (typeof value === "boolean") return true;
    if (Array.isArray(value))
      return (
        value.length <= 128 &&
        value.every((child) => valid(child, "", depth + 1))
      );
    if (typeof value !== "object" || !value) return false;
    return Object.entries(value).every(([field, child]) => {
      if (idMaps.has(key))
        return opaqueId.test(field) && valid(child, "", depth + 1);
      if (!lightingFields.has(field)) return false;
      if (field === "source")
        return child === "wake_sleep_presets" || child === "follow_time";
      return valid(child, field, depth + 1);
    });
  }
  // Check depth before stringifying an untrusted document.
  return (
    valid(record, source, 0) &&
    new TextEncoder().encode(JSON.stringify(record)).length <= 16384
  );
}
const selectedDocuments = z
  .record(z.string(), z.unknown())
  .refine((documents) => {
    const entries = Object.entries(documents);
    return (
      entries.length > 0 &&
      entries.length <= 10 &&
      entries.every(([source, record]) => lightingRecord(source, record))
    );
  }, "invalid_lighting_document");
export const configurationSchema = z.union([
  z.strictObject({ documents: selectedDocuments }),
  legacyConfiguration,
]);
type TargetContext = {
  ref: string;
  included?: boolean;
  name?: string;
  configuration?: z.infer<typeof configurationSchema>;
};
export function validHouseholdContext(
  targets: TargetContext[],
  shareLegacy?: boolean,
) {
  let bytes = 0;
  return targets.every(({ ref, included, name, configuration }) => {
    if (name !== undefined && (!included || !sourcesByKind[ref[0]]))
      return false;
    if (!configuration) return true;
    if (!included) return false;
    if (!("documents" in configuration)) return shareLegacy === true;
    const sources = sourcesByKind[ref[0]] ?? [];
    if (
      !Object.keys(configuration.documents).every((key) =>
        sources.includes(key),
      )
    )
      return false;
    const primary = configuration.documents[sources[0]];
    if (primary && typeof primary === "object" && !Array.isArray(primary)) {
      const id =
        ref.startsWith("r_") && "room_id" in primary
          ? primary.room_id
          : "id" in primary
            ? primary.id
            : undefined;
      if (id !== undefined && id !== ref) return false;
    }
    bytes += new TextEncoder().encode(
      JSON.stringify(configuration.documents),
    ).length;
    return bytes <= 160 * 1024;
  });
}
export type ReadResult = { target: string; operation: string; value: unknown };
export function householdReads(targets: TargetContext[]): ReadResult[] {
  return targets.flatMap((target) => {
    if (!target.included || !target.configuration) return [];
    if ("documents" in target.configuration) {
      const groups = new Map<string, Record<string, unknown>>();
      for (const [source, record] of Object.entries(
        target.configuration.documents,
      )) {
        const operation = ["profile", "profile_override"].includes(source)
          ? "read_profile_curve"
          : ["room", "preferences", "lights", "device"].includes(source)
            ? target.ref.startsWith("r_")
              ? "explain_room_output"
              : "read_lighting_state"
            : "read_automation_settings";
        const values = groups.get(operation) ?? {};
        values[source] = record;
        groups.set(operation, values);
      }
      return Array.from(groups, ([operation, value]) => ({
        target: target.ref,
        operation,
        value,
      }));
    }
    const { profile, schedule, scene, ...room } = target.configuration;
    const results: ReadResult[] = [];
    if (Object.keys(room).length)
      results.push({
        target: target.ref,
        operation: "explain_room_output",
        value: room,
      });
    if (profile)
      results.push({
        target: target.ref,
        operation: "read_profile_curve",
        value: profile,
      });
    if (schedule || scene)
      results.push({
        target: target.ref,
        operation: "read_automation_settings",
        value: schedule ?? scene,
      });
    return results;
  });
}
