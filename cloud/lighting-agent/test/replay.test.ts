import assert from "node:assert/strict";
import { test } from "node:test";
import { replay } from "../eval/replay.ts";

test("replay correlates a logged photo and read follow-up and compares decisions without printing payloads", async () => {
  const turn = "fixture-turn";
  const text = "It's cloudy out, adjust the home";
  const body = {
    metadata: { rhythm_prompt: "assistant,lookup" },
    input: [
      { role: "developer", content: "Old policy. Tool definitions: {}" },
      { role: "user", content: [{ type: "input_text", text }, { type: "input_image", image_url: "data:image/jpeg;base64,private_fixture" }] },
    ],
  };
  const response = (room_query: string | null) => ({
    status: "completed",
    output: [{
      type: "message",
      content: [{ type: "output_text", text: JSON.stringify({ text: "Fixture answer", steps: [], room_query }) }],
    }],
  });
  const transcript: string[] = [];
  let modelCalls = 0;
  const changed = await replay(turn, {
    CLOUDFLARE_ACCOUNT_ID: "account",
    CLOUDFLARE_AI_GATEWAY_ID: "gateway",
    CLOUDFLARE_AI_GATEWAY_READ_TOKEN: "read-fixture",
    OPENAI_API_KEY: "provider-fixture",
    RHYTHM_CHAT_MODEL: "other-model",
  }, async (input, init) => {
    const url = new URL(String(input));
    if (url.host === "api.openai.com") {
      assert.equal(new Headers(init?.headers).get("authorization"), "Bearer provider-fixture");
      const sent = JSON.parse(String(init?.body));
      assert.equal(sent.model, "other-model");
      assert.equal(sent.store, false);
      assert.match(sent.input[0].content, /asks? to change|reasons for the change/);
      assert.doesNotMatch(sent.input[0].content, /Old policy/);
      assert.deepEqual(sent.input[1], body.input[1]);
      return Response.json(response(modelCalls++ === 0 ? "" : null));
    }
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer read-fixture");
    if (url.pathname.endsWith("/logs")) {
      assert.equal(url.searchParams.get("search"), turn);
      return Response.json({ result: [2, 1, 99].map((call) => ({
        id: String(call), created_at: "2026-01-01", success: true,
        metadata: JSON.stringify({ turn: call === 99 ? "unrelated" : turn, call }),
      })) });
    }
    if (url.pathname.endsWith("/request")) return Response.json(body);
    assert.match(url.pathname, /\/[12]\/response$/);
    return new Response("event: response.completed\ndata: " +
      JSON.stringify({ type: "response.completed", response: response(null) }) + "\n\n");
  }, (line) => transcript.push(line));
  assert.equal(changed, 1);
  assert.equal(modelCalls, 2);
  assert.deepEqual(transcript, [
    "Call 1: changed (room_query)",
    "Call 2: unchanged",
    "1 of 2 model decisions changed",
  ]);
  assert.doesNotMatch(transcript.join("\n"), /cloudy|private_fixture|provider-fixture/);
});
