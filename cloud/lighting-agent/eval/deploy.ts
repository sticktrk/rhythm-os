import { execFileSync } from "node:child_process";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";

const args = process.argv.slice(2);
if (args.length && !(args.length === 1 && args[0] === "--dry-run"))
  throw new Error("Use npm run deploy or npm run deploy -- --dry-run");

// The live suite (npm run eval) spends provider tokens, so it runs only when
// someone starts it. Deploying never contacts the model provider.
const { model } = lightingModelSettings(process.env.RHYTHM_CHAT_MODEL);
execFileSync(
  "wrangler",
  ["deploy", ...args, "--var", `RHYTHM_CHAT_MODEL:${model}`],
  { stdio: "inherit" },
);
