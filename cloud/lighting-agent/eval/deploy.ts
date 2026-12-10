import { execFileSync } from "node:child_process";
import { lightingModelSettings } from "../../../tools/app/supabase/functions/_shared/lighting_model.ts";

const args = process.argv.slice(2);
if (args.length && !(args.length === 1 && args[0] === "--dry-run"))
  throw new Error("Use npm run deploy or npm run deploy -- --dry-run");

const { model } = lightingModelSettings(process.env.RHYTHM_CHAT_MODEL);
if (!args.length) {
  if (!process.env.OPENAI_API_KEY)
    throw new Error("OPENAI_API_KEY is required for the pre-deploy lighting evaluation");
  execFileSync("npm", ["run", "eval"], {
    stdio: "inherit",
    env: { ...process.env, RHYTHM_CHAT_MODEL: model },
  });
}
execFileSync(
  "wrangler",
  [
    "deploy", ...args, "--var", `RHYTHM_CHAT_MODEL:${model}`,
    ...(process.env.REMOTE_MCP_CHAT === "true" ? ["--var", "REMOTE_MCP_CHAT:true"] : []),
    ...(process.env.RHYTHM_AI_GATEWAY_URL
      ? ["--var", `RHYTHM_AI_GATEWAY_URL:${process.env.RHYTHM_AI_GATEWAY_URL}`]
      : []),
  ],
  { stdio: "inherit" },
);
