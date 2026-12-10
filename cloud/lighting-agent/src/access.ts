import { z } from "zod";
import type { Env } from "./index.ts";
import { Failure, id } from "./planner.ts";

export async function access(
  env: Env,
  bearer: string,
  home: string,
  instance: string,
  action: "identity" | "check" | "reserve" | "agent_check" | "agent_reserve",
) {
  const res = await fetch(
    new URL("/functions/v1/lighting-agent-access", env.SUPABASE_URL),
    {
      method: "POST",
      redirect: "manual",
      cache: "no-store",
      headers: {
        authorization: bearer,
        apikey: env.SUPABASE_PUBLISHABLE_KEY,
        "content-type": "application/json",
      },
      body: JSON.stringify({ home, instance, action }),
      signal: AbortSignal.timeout(10000),
    },
  );
  if (!res.ok)
    throw new Failure(
      [401, 403, 429].includes(res.status) ? res.status : 503,
      "account_unavailable",
    );
  return z.object({
    actor: id,
    hub: id.optional(),
    mcp_url: z.string().url().nullable().optional(),
  }).parse(await res.json());
}
