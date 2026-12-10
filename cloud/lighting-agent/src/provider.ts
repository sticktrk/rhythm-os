export type ProviderConfiguration = {
  OPENAI_API_KEY?: string;
  RHYTHM_CHAT_MODEL?: string;
  RHYTHM_AI_GATEWAY_URL?: string;
  RHYTHM_AI_GATEWAY_TOKEN?: string;
  CF_VERSION_METADATA?: { id: string };
};

export type ModelTrace = {
  turn: string;
  account: string;
  conversation: string;
  route: string;
  worker_version?: string;
  call?: number;
};

export function openAIConfiguration(
  config: ProviderConfiguration,
  trace?: ModelTrace,
): { baseURL: string; headers: Record<string, string> } {
  const baseURL = config.RHYTHM_AI_GATEWAY_URL?.trim().replace(/\/$/, "");
  if (!baseURL) return { baseURL: "https://api.openai.com/v1", headers: {} };
  // This setting selects the gateway, never a different provider host.
  if (!/^https:\/\/gateway\.ai\.cloudflare\.com\/v1\/[a-zA-Z0-9_-]+\/[a-zA-Z0-9_-]+\/openai$/.test(baseURL))
    throw new Error("invalid_gateway_configuration");

  const headers: Record<string, string> = {
    "cf-aig-collect-log": "true",
    "cf-aig-collect-log-payload": "true",
    "cf-aig-skip-cache": "true",
  };
  const token = config.RHYTHM_AI_GATEWAY_TOKEN?.trim();
  if (token) headers["cf-aig-authorization"] = "Bearer " + token;
  if (trace)
    headers["cf-aig-metadata"] = JSON.stringify({
      ...trace,
      worker_version: config.CF_VERSION_METADATA?.id ?? trace.worker_version ?? "local",
    });
  return { baseURL, headers };
}
