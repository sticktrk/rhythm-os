import { execFileSync } from "node:child_process";
import {
  DEFAULT_LIGHTING_MODEL,
  lightingModelSettings,
} from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";

const args = process.argv.slice(2);
if (args.length && !(args.length === 1 && args[0] === "--dry-run"))
  throw new Error("Use npm run deploy or npm run deploy -- --dry-run");

const { model } = lightingModelSettings(process.env.RHYTHM_CHAT_MODEL);
if (!args.includes("--dry-run")) {
  execFileSync("python3", ["../../tools/ci/lighting_release_evaluations.py"], {
    stdio: "inherit",
  });
  // The trusted branch workflow evaluates the checked-in default. Overrides
  // must pass the same synthetic home and grader before this invocation ships.
  if (model !== DEFAULT_LIGHTING_MODEL)
    execFileSync("npm", ["run", "eval"], { stdio: "inherit" });
}
execFileSync(
  "wrangler",
  ["deploy", ...args, "--var", `RHYTHM_CHAT_MODEL:${model}`],
  { stdio: "inherit" },
);
