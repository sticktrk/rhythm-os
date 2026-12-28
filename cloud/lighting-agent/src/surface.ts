import { z } from "zod";
import { Validator, type Schema } from "@cfworker/json-schema";
import controlCatalog from "./control-catalog.json" with { type: "json" };
export { controlCatalog };
const catalogValidator = new Validator(
  controlCatalog as unknown as Schema,
  "2020-12",
);
const tuningProperties = controlCatalog.$defs.RoomTuning.properties;

export const outcomeSettings =
  controlCatalog.$defs.Outcome.properties.component.enum;
export const outcomeSchema = z.strictObject({
  component: z.enum(outcomeSettings),
  target: z.string().regex(/^r_[0-9a-f]{24}$/),
});
export type OutcomeControl = z.infer<typeof outcomeSchema>;
export const outcomeSystem =
  "The phone also offers outcome controls: explain_room for a local diagnosis, choose_room for a choice, day_comparison or color_timeline for viewing predictions, try_now to offer a temporary trial, and keep_or_revert to review an existing trial. Return outcome with component and the room reference, empty steps and no other control. Controls carry no settings or approval. When the resident asks for a lasting change propose a reviewed plan; its review already includes the comparison.";
export const lightChoicesSystem =
  "When a request concerns one light in this room and the resident still needs to select it, return the choose_light outcome with the included room reference and empty steps. This includes keeping one light white through its daily cycle, even if the room offers no tools. The phone shows the room’s own lights for selection. Never substitute a room-wide or temporary change.";

// Room tuning values are household settings. The model only suggests a value;
// the phone seeds names, readings and bounds locally into the surface.
export const tuningSettings = tuningProperties.setting.enum;
const tuningValue = (
  setting: (typeof tuningSettings)[number],
  value: number,
) =>
  setting === "minimum_brightness"
    ? Number.isInteger(value) && value >= 1 && value <= 100
    : Number.isFinite(value) && value >= 0.2 && value <= 2;
const roomRef = z.string().regex(/^r_[0-9a-f]{24}$/);

export const surfaceSchema = z
  .strictObject({
    component: z.literal("room_tuning"),
    target: roomRef,
    setting: z.enum(tuningSettings),
    value: z.number().nullable(),
  })
  .refine((s) => s.value === null || tuningValue(s.setting, s.value));
export type Surface = z.infer<typeof surfaceSchema>;

export const proposeSchema = z.strictObject({
  id: z.uuid(),
  step: z.strictObject({
    target: roomRef,
    operation: z.literal("plan_room_tuning"),
    arguments: z
      .strictObject({ setting: z.enum(tuningSettings), value: z.number() })
      .refine((a) => tuningValue(a.setting, a.value)),
  }),
});

export const surfaceSystem = [
  "The phone can show a room tuning control. Use it when the resident asks for a lasting change to how bright a room stays in the evening, after dusk or at its dimmest (setting minimum_brightness, an integer percent from 1 to 100), or how long the evening brightness holds (setting evening_brightness_width, a number from 0.2 to 2.0).",
  'Then reply with text, empty steps and surface: {"component":"room_tuning","target":<one included room reference>,"setting":<setting>,"value":<suggested number or null>}. The resident adjusts and reviews the value on the phone.',
  "Keep using steps for immediate changes such as brighter or warmer now. Never combine a surface with steps.",
].join(" ");

// Fixed A2UI v1.0 messages. The Worker never sends a data model.
export function expandSurface(surface: Surface, turn: string) {
  const surfaceId = "tuning-" + turn;
  const messages = [
    {
      version: "1.0",
      createSurface: { surfaceId, catalogId: controlCatalog.$id },
    },
    {
      version: "1.0",
      updateComponents: {
        surfaceId,
        components: [
          {
            id: tuningProperties.id.const,
            component: tuningProperties.component.const,
            target: surface.target,
            setting: surface.setting,
            ...(surface.value === null ? {} : { suggested: surface.value }),
            roomName: tuningProperties.roomName.const,
            value: tuningProperties.value.const,
            current: tuningProperties.current.const,
            minimum: tuningProperties.minimum.const,
            maximum: tuningProperties.maximum.const,
            onReview: tuningProperties.onReview.const,
          },
        ],
      },
    },
  ];
  if (!catalogValidator.validate(messages).valid)
    throw new Error("invalid_surface");
  return messages;
}
