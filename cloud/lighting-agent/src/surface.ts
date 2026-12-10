import { z } from "zod";

// Room tuning values are household settings. The model only suggests a value;
// the phone seeds names, readings and bounds locally into the surface.
export const tuningSettings = [
  "minimum_brightness",
  "evening_brightness_width",
] as const;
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

const catalogId = "https://rhythm.lighting/a2ui/catalog/v1.json";
const household = (key: string) => ({ "@path": "/household/" + key });

// Fixed A2UI v1.0 messages. The Worker never sends a data model.
export function expandSurface(surface: Surface, turn: string) {
  const surfaceId = "tuning-" + turn;
  return [
    { version: "1.0", createSurface: { surfaceId, catalogId } },
    {
      version: "1.0",
      updateComponents: {
        surfaceId,
        components: [
          {
            id: "root",
            component: "RoomTuning",
            target: surface.target,
            setting: surface.setting,
            ...(surface.value === null ? {} : { suggested: surface.value }),
            roomName: household("room_name"),
            value: household("value"),
            current: household("current"),
            minimum: household("minimum"),
            maximum: household("maximum"),
            onReview: { event: { name: "review_room_tuning" } },
          },
        ],
      },
    },
  ];
}
