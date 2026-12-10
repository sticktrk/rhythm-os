// Invoked by the Rust scenario with a synthetic installation and its live
// contract. The scenario applies and grades the response on a fresh hub per case.
import { readFileSync, writeFileSync } from "node:fs";
import { infer, turnSchema } from "../src/planner.ts";
import { evaluateRemoteChat } from "./remote-model.ts";

if (!process.env.OPENAI_API_KEY)
  throw new Error(
    "OPENAI_API_KEY is required for the live lighting evaluations",
  );
const fixture = JSON.parse(readFileSync(0, "utf8"));
type EvaluationCase = {
  request: string;
  outcome?: string;
  requires_read?: boolean;
  clarifies_scope?: boolean;
};
const cases: EvaluationCase[] = JSON.parse(
  readFileSync(new URL("./requests.json", import.meta.url), "utf8"),
);
const room = "r_0123456789abcdef01234567";
const outputs = [];
for (const { request, outcome, requires_read, clarifies_scope } of cases) {
  const turn = turnSchema.parse({
    turn: crypto.randomUUID(),
    selected: clarifies_scope ? null : room,
    room_lookup: clarifies_scope === true,
    surfaces: false,
    messages: [{ role: "user", text: request }],
    targets: clarifies_scope ? [] : [
      {
        ref: room,
        included: true,
        tools: fixture.contract.operations.map((op: { id: string }) => op.id),
        reading: fixture.reading,
      },
    ],
    ...(clarifies_scope ? {} : { contract: fixture.contract }),
    ...(outcome ? fixture.outcomes?.[outcome] : {}),
  });
  let readFollowups = 0;
  const result = await infer(
    {
      OPENAI_API_KEY: process.env.OPENAI_API_KEY,
      RHYTHM_CHAT_MODEL: process.env.RHYTHM_CHAT_MODEL,
    },
    turn,
    undefined,
    fetch,
    async () => {
      readFollowups++;
    },
  );
  // A lucky first-turn guess must not pass a configuration-grounded case.
  if (requires_read && readFollowups !== 1)
    throw new Error(
      `Expected one household configuration read follow-up for ${outcome}`,
    );
  outputs.push(result);
}
writeFileSync(process.argv[2], JSON.stringify(outputs));

await evaluateRemoteChat(fixture.remote_tools);
