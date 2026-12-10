import { Validator, type Schema } from "@cfworker/json-schema";
import { z } from "zod";

type Scalar = null | boolean | number | string;
type Json = Scalar | Json[] | { [field: string]: Json };
// workerd's RPC serializability type expands each layer at compile time.
type DocumentValue<D extends 0[] = []> =
  | Scalar
  | (D["length"] extends 12
      ? never
      : DocumentValue<[0, ...D]>[] | Record<string, DocumentValue<[0, ...D]>>);
const field = /^[a-zA-Z_][a-zA-Z0-9_]{0,63}$/;
const safeField = (key: string) =>
  field.test(key) &&
  key !== "prototype" &&
  !Object.hasOwn(Object.prototype, key);

// Bound both the depth and total work before validating against a schema supplied
// by a phone. A hub contract only uses inline schemas; it never needs remote refs,
// custom regex programs, custom formats or executable validators.
function boundedValue(
  v: unknown,
  depth: number,
  budget: { left: number; maxDepth: number },
): v is Json {
  if (depth > budget.maxDepth || --budget.left < 0) return false;
  if (v === null || typeof v === "boolean") return true;
  if (typeof v === "number") return Number.isFinite(v);
  if (typeof v === "string") return v.length <= 1024;
  if (Array.isArray(v))
    return (
      v.length <= 128 && v.every((x) => boundedValue(x, depth + 1, budget))
    );
  return (
    typeof v === "object" &&
    Object.entries(v).every(
      ([key, value]) =>
        safeField(key) && boundedValue(value, depth + 1, budget),
    )
  );
}
export const documentSchema = z.custom<Record<string, DocumentValue>>(
  (v) =>
    v !== null &&
    typeof v === "object" &&
    !Array.isArray(v) &&
    boundedValue(v, 0, { left: 1024, maxDepth: 12 }) &&
    JSON.stringify(v).length <= 8192,
);

const jsonTypes = new Set([
  "object",
  "array",
  "number",
  "integer",
  "string",
  "boolean",
  "null",
]);
function supportedSchema(v: unknown): v is Schema {
  if (!v || typeof v !== "object" || Array.isArray(v)) return false;
  return Object.entries(v).every(([k, x]) => {
    switch (k) {
      case "type":
        return (Array.isArray(x) ? x : [x]).every((t) => jsonTypes.has(t));
      // The hub's clock grammar is the only pattern it currently publishes.
      // Never compile an arbitrary regular expression from an HTTP request.
      case "pattern":
        return x === "^([01][0-9]|2[0-3]):[0-5][0-9]$";
      case "uniqueItems":
        return typeof x === "boolean";
      case "description":
      case "title":
        return typeof x === "string";
      case "minimum":
      case "maximum":
        return Number.isFinite(x);
      case "minLength":
      case "maxLength":
      case "minItems":
      case "maxItems":
      case "minProperties":
      case "maxProperties":
        return Number.isInteger(x) && x >= 0;
      case "enum":
        return Array.isArray(x) && x.length > 0;
      case "const":
        return true;
      case "required":
        return (
          Array.isArray(x) &&
          x.every((k) => typeof k === "string" && safeField(k))
        );
      case "properties":
        return (
          x &&
          typeof x === "object" &&
          !Array.isArray(x) &&
          Object.entries(x).every(
            ([name, s]) => safeField(name) && supportedSchema(s),
          )
        );
      case "additionalProperties":
        return typeof x === "boolean" || supportedSchema(x);
      case "items":
        return supportedSchema(x);
      case "anyOf":
      case "oneOf":
        return (
          Array.isArray(x) &&
          x.length > 0 &&
          x.length <= 8 &&
          x.every(supportedSchema)
        );
      default:
        return false;
    }
  });
}
const inputSchema = z.custom<Schema>(
  (v) =>
    boundedValue(v, 0, { left: 2048, maxDepth: 24 }) &&
    supportedSchema(v) &&
    v.type === "object" &&
    v.additionalProperties === false,
);
const topicId = z.string().regex(/^[a-z0-9][a-z0-9_.-]{0,63}$/);
export const contractSchema = z
  .strictObject({
    operations: z
      .array(
        z.strictObject({
          id: z.string().regex(/^plan_[a-z0-9_]{1,58}$/),
          description: z.string().max(1024),
          input_schema: inputSchema,
          guidance_topics: z.array(topicId).max(16),
        }),
      )
      .max(64),
    guidance_topics: z
      .array(
        z.strictObject({
          id: topicId,
          title: z.string().max(128),
          text: z.string().max(4096),
        }),
      )
      .max(32),
  })
  .refine(
    (c) =>
      new Set(c.operations.map((op) => op.id)).size === c.operations.length &&
      new Set(c.guidance_topics.map((topic) => topic.id)).size ===
        c.guidance_topics.length,
  );
export type Contract = z.infer<typeof contractSchema>;
export function acceptsDocument(
  contract: Contract,
  operation: string,
  args: unknown,
) {
  const op = contract.operations.find((item) => item.id === operation);
  return !!op && new Validator(op.input_schema, "2019-09").validate(args).valid;
}
export function relevantContract(
  contract: Contract | undefined,
  tools: Set<string>,
) {
  if (!contract) return undefined;
  const operations = contract.operations.filter((op) => tools.has(op.id));
  const ids = new Set(operations.flatMap((op) => op.guidance_topics));
  return {
    operations,
    guidance_topics: contract.guidance_topics.filter((topic) =>
      ids.has(topic.id),
    ),
  };
}
