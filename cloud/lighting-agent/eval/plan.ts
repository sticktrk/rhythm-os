// This process accepts only projected phone turns. It has no Worker, account,
// conversation store or hub connection. A fresh import picks up prompt edits.
import { readFileSync } from "node:fs";
import { parseEnv } from "node:util";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";
import { Failure, infer, turnSchema } from "../src/planner.ts";

const file = process.env.RHYTHM_PLANNER_ENV_FILE;
const key =
  process.env.OPENAI_API_KEY || (file && parseEnv(readFileSync(file, "utf8")).OPENAI_API_KEY);
if (!key?.trim()) {
  console.error("Set OPENAI_API_KEY or point RHYTHM_PLANNER_ENV_FILE at a local .env file.");
  process.exit(1);
}
const model = lightingModelSettings(process.env.RHYTHM_CHAT_MODEL).model;
if (process.argv[2] === "--config") {
  console.log(JSON.stringify({ model, commands: process.argv.slice(3) }));
} else {
  const turn = turnSchema.parse(JSON.parse(readFileSync(0, "utf8")));
  try {
    const decision = await infer({ OPENAI_API_KEY: key, RHYTHM_CHAT_MODEL: model }, turn);
    console.log(JSON.stringify({ model, decision }));
  } catch (error) {
    console.log(
      JSON.stringify({
        model,
        error: error instanceof Failure ? error.message : "invalid_proposal",
      }),
    );
  }
}
