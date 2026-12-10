import { pathToFileURL } from "node:url";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";
import { replayLegacyInstructions } from "../src/planner.ts";
import { remoteChatSystem } from "../src/remote_chat_prompt.ts";

type Fields = Record<string, unknown>;
type GatewayLog = {
  id: string;
  created_at: string;
  metadata?: string | Fields;
  success: boolean;
};
type ProviderRequest = Fields & {
  input: Array<Fields>;
  metadata?: Fields;
};

const fields = (value: unknown): value is Fields =>
  typeof value === "object" && value !== null && !Array.isArray(value);

export function refreshPrompt(request: ProviderRequest, model?: string): Fields {
  if (!Array.isArray(request.input))
    throw new Error("Missing recorded Responses input");
  const legacy = request.metadata?.rhythm_prompt;
  const input = [...request.input];
  let instructions = request.instructions;
  if (typeof legacy === "string") {
    const first = input[0];
    if (first?.role !== "developer" || typeof first.content !== "string")
      throw new Error("Missing recorded legacy developer prompt");
    input[0] = { ...first, content: replayLegacyInstructions(first.content, legacy) };
  } else if (typeof instructions === "string") {
    instructions = remoteChatSystem;
  } else {
    const first = input[0];
    if (!["system", "developer"].includes(String(first?.role)))
      throw new Error("Missing recorded chat system prompt");
    input[0] = { ...first, content: remoteChatSystem };
  }
  return {
    ...request,
    model: lightingModelSettings(model).model,
    input,
    ...(instructions === undefined ? {} : { instructions }),
    store: false,
  };
}

function ordered(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(ordered);
  if (!fields(value)) return value;
  return Object.fromEntries(
    Object.keys(value).sort().map((key) => [key, ordered(value[key])]),
  );
}

function parsed(text: string): unknown {
  try { return JSON.parse(text) as unknown; }
  catch { return text.trim(); }
}

function responseEnvelope(raw: string): unknown {
  if (!raw.trimStart().startsWith("event:") && !raw.trimStart().startsWith("data:"))
    return parsed(raw);
  for (const line of raw.split(/\r?\n/)) {
    if (!line.startsWith("data:")) continue;
    const event = parsed(line.slice(5));
    if (fields(event) && event.type === "response.completed") return event.response;
  }
  throw new Error("Recorded Responses stream has no completed event");
}

export function decision(raw: string): Fields {
  const envelope = responseEnvelope(raw);
  if (!fields(envelope) || envelope.status !== "completed" || !Array.isArray(envelope.output))
    throw new Error("Recorded Responses output is incomplete");
  const calls = envelope.output.filter((item) => item.type === "function_call");
  if (calls.length) return {
    tools: calls.map(({ name, arguments: args }) => ({
      name, arguments: ordered(typeof args === "string" ? parsed(args) : args),
    })),
  };
  const text = envelope.output
    .filter((item) => item.type === "message" && item.phase !== "commentary")
    .flatMap((item) => item.content ?? [])
    .filter((part) => part.type === "output_text")
    .map((part) => part.text).join("");
  if (!text) throw new Error("Recorded Responses output has no decision");
  const value = parsed(text);
  if (!fields(value)) return { text: value };
  const { text: prose, ...structured } = value;
  const action = Object.entries(structured).some(([key, part]) =>
    key !== "room_query" &&
    (Array.isArray(part) ? part.length > 0 : part !== null && part !== undefined));
  return (action ? ordered(structured) : { text: prose, ...ordered(structured) as Fields }) as Fields;
}

export function changedFields(before: Fields, after: Fields): string[] {
  return [...new Set([...Object.keys(before), ...Object.keys(after)])].sort()
    .filter((key) => JSON.stringify(ordered(before[key])) !== JSON.stringify(ordered(after[key])));
}

function required(env: NodeJS.ProcessEnv, key: string): string {
  const value = env[key];
  if (!value) throw new Error(`${key} is required`);
  return value;
}

export async function replay(
  turn: string,
  env: NodeJS.ProcessEnv,
  http: typeof fetch = fetch,
  report: (line: string) => void = console.log,
) {
  if (!/^[a-zA-Z0-9_-]{1,128}$/.test(turn)) throw new Error("Expected an opaque turn ID");
  const account = encodeURIComponent(required(env, "CLOUDFLARE_ACCOUNT_ID"));
  const gateway = encodeURIComponent(required(env, "CLOUDFLARE_AI_GATEWAY_ID"));
  const token = required(env, "CLOUDFLARE_AI_GATEWAY_READ_TOKEN");
  const apiKey = required(env, "OPENAI_API_KEY");
  const base = `https://api.cloudflare.com/client/v4/accounts/${account}/ai-gateway/gateways/${gateway}/logs`;
  async function read(path: string) {
    const response = await http(base + path, {
      headers: { Authorization: "Bearer " + token },
      redirect: "error",
      signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`AI Gateway log API returned HTTP ${response.status}`);
    return response;
  }

  const list = await (await read(`?per_page=100&search=${encodeURIComponent(turn)}`)).json() as {
    result: GatewayLog[];
  };
  const logs = list.result.flatMap((row) => {
    const metadata = typeof row.metadata === "string" ? parsed(row.metadata) : row.metadata;
    return fields(metadata) && metadata.turn === turn ? [{ ...row, metadata }] : [];
  }).sort((a, b) => Number(a.metadata.call ?? 0) - Number(b.metadata.call ?? 0) ||
    a.created_at.localeCompare(b.created_at));
  if (!logs.length) throw new Error("No AI Gateway calls found for that turn ID");

  let changes = 0;
  for (const [index, entry] of logs.entries()) {
    if (!entry.success) throw new Error(`Recorded call ${index + 1} failed at the provider`);
    const path = "/" + encodeURIComponent(entry.id);
    const [request, recorded] = await Promise.all([
      read(path + "/request").then((response) => response.json() as Promise<ProviderRequest>),
      read(path + "/response").then((response) => response.text()),
    ]);
    const provider = await http("https://api.openai.com/v1/responses", {
      method: "POST",
      headers: { Authorization: "Bearer " + apiKey, "content-type": "application/json" },
      redirect: "error",
      signal: AbortSignal.timeout(90_000),
      body: JSON.stringify(refreshPrompt(request, env.RHYTHM_CHAT_MODEL)),
    });
    if (!provider.ok) throw new Error(`OpenAI replay returned HTTP ${provider.status}`);
    const differences = changedFields(decision(recorded), decision(await provider.text()));
    if (differences.length) changes++;
    report(`Call ${index + 1}: ${differences.length ? "changed (" + differences.join(", ") + ")" : "unchanged"}`);
  }
  report(`${changes} of ${logs.length} model decisions changed`);
  return changes;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [turn, ...extra] = process.argv.slice(2);
  try {
    if (!turn || extra.length) throw new Error("Use npm run replay -- <turn-id>");
    // Changed decisions are reported; only failure to replay is a command error.
    await replay(turn, process.env);
  } catch (error) {
    // JSON parsing can quote private chat data. Print fixed errors only.
    console.error(error instanceof SyntaxError ? "Replay input or provider output is invalid JSON" :
      error instanceof Error ? error.message : "Replay failed");
    process.exitCode = 1;
  }
}
