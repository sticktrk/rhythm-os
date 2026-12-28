# Resident lighting agent

## Hosted Remote MCP chat

When the Worker advertises `remote_mcp_chat` at `POST /v2/open`, supported
apps use v3 for the selected installation. The phone posts a text or photo
turn and polls `POST /v3/status` for the saved replies. The Worker runs the
Cloudflare Agents SDK chat and discovers operation schemas and guidance from
the selected hub's MCP server. Chat continues if the app goes into the
background. The app resumes it when reopened. Chat expires after seven days of inactivity.
The v3 allowance is one quota
reservation per turn, with an eight-call limit and an 80-second deadline.

The hub requires a managed Remote access tunnel, Remote MCP and a dedicated
assistant credential issued by the local owner. Supabase resolves the
registered tunnel and rechecks the signed-in resident and installation
before each MCP request. The Worker stores the dedicated credential
encrypted. The hub computes previews and requires owner approval before
persistent writes. The app shows pending plans and submits the owner's
decision to the hub. The next status request reads that result from the hub
and saves it in the conversation. Clear chat detaches the credential and
erases saved messages. Account erasure clears indexed v3 conversations.

Set `REMOTE_MCP_CHAT=true` and configure `CHAT_CREDENTIAL_KEY` as a Worker
secret containing a base64-encoded random 32-byte key to enable v3. Deploy
the updated Supabase access function and supported hub firmware before
enabling it. For a Cloudflare Workers Paid deployment, an optional
`WORKER_LOADER` binding enables Code Mode. Generated code runs in an isolated
Worker with network access disabled and can invoke the same scoped hub tools.
[Dynamic Workers availability](https://developers.cloudflare.com/dynamic-workers/pricing/)

## Logging and replay

Set `RHYTHM_AI_GATEWAY_URL` to
`https://gateway.ai.cloudflare.com/v1/<account>/<gateway>/openai`. Set
`RHYTHM_AI_GATEWAY_TOKEN` as a Worker secret for an authenticated gateway.
Without a gateway URL the Worker calls OpenAI directly. The Worker sends
requests with payload logging enabled and caches bypassed. AI Gateway
metadata carries the turn ID, account ID, conversation, route, call number
and Worker version. Workers Logs use structured request and outcome events.
Automatic invocation logs are disabled because they can collect headers and
request metadata.

Model request and response logs can include chats, photos, room and scene
names, offered tools, and tool results. Gateway retention and deletion are
separate from the Worker's clear-chat or account-erasure path. New gateway
accounts follow Workers Logs limits of up to seven days and 256 KB per log.
Check the configured account's policy and verify the complete request and
response for a representative photo turn and a read follow-up before broad
rollout. Photo payloads and long requests may exceed the gateway limit.
[AI Gateway limits](https://developers.cloudflare.com/ai-gateway/reference/limits/) ·
[Workers Logs limits](https://developers.cloudflare.com/workers/observability/logs/workers-logs/#limits)

From this directory, set `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_AI_GATEWAY_ID`,
`CLOUDFLARE_AI_GATEWAY_READ_TOKEN` (AI Gateway Read), and `OPENAI_API_KEY` in
your shell, then run `npm run replay -- <turn-id>`. Set `RHYTHM_CHAT_MODEL`
to compare a different model. Replay uses the current prompt with each
recorded model call's input, tools and previous results. It reports changed
decision fields and never calls the home. Keep raw conversations in the
authorized gateway. Curate synthetic or sanitized regression cases in
`eval/`.

## Compatibility with v2

Flutter discovers this Worker through the authenticated `lighting-agent-access` Edge Function. The phone resolves household names to scoped references and handles hub previews, approval, execution and readback. The Worker holds the public Supabase key. Supabase verifies the resident, the selected installation and membership on each request and reserves the existing daily lighting-chat allowance before inference.

The Cloudflare Agents SDK stores bounded progress in a SQLite Durable Object for each resident and installation. Clearing the conversation rotates its session and opaque target references. Concurrent phones share the same reviewed plan. Each step has one execution claim. A lost acknowledgement can be inspected from either phone. Read progress using `POST /v1/status` after reconnecting. Account deletion queues erasure through a resident-owned object index. Inactivity expires progress after seven days.

OpenAI GPT-6.2 Sol powers lighting conversations, room lookup, scene palettes and photo interpretation through the Responses API. The Worker sends recent messages, selected display names and relevant lighting readings with `store: false`. For optional JPEGs sent to `POST /v2/photo`, it decodes and re-encodes the image before including it in the same request. In v2 the phone holds the transcript, and the conversation object stores structured outcomes. [OpenAI model details](https://developers.openai.com/api/docs/models/gpt-6.2-sol)

### Test the lighting planner locally

Run `tools/plan-lights` from the repository root with Flutter, Node 24+,
the app's Flutter dependencies and this directory's `npm ci` dependencies.
Set `OPENAI_API_KEY` in the shell or point `RHYTHM_PLANNER_ENV_FILE` at a
local file containing that key. The provider key stays on the server.

```sh
tools/plan-lights
# Or run one or more commands in the terminal
tools/plan-lights "Switch everything off" "Warm up the kitchen"
```

Open <http://127.0.0.1:4717/>. Set `PORT` to change the port. Enter a phrase
and press Enter. The page shows the proposed operations and room coverage.
View JSON shows the phone's scoped turn and the validated decision. Select
a recent run to inspect it again without making another model call.

The page uses the checkout's voice room matching and v2 planner with the
same model settings as the Worker, including any `RHYTHM_CHAT_MODEL`
override. It sends commands and synthetic lighting context to OpenAI.
Normal API charges apply. A room lookup can require a second call. Each run
starts from the selected sample state and stops before any plan is prepared
or executed. Only temporary lighting tools are available. There is no paired
hub, audio input or account connection. The next run picks up TypeScript
prompt edits. Restart for Dart edits and refresh for page edits.

### Whole-home voice adjustments

When `/v2/open` advertises `whole_home_adjustments`, the phone can resolve
a home request directly or let the model choose `select_home` during
room lookup. An immediate voice adjustment without a location defaults
to the whole home. An unknown room or an unresolved exclusion does not.
A lookup cannot change a light. During home lookup the model sees the
spoken request alone. It chooses a location before the phone supplies the
available controls. A recognizable look with a missing duration uses the
usual estimate. A request that ends before the setting, such as “set the
lights to”, gets a short retry hint and no plan. The Worker logs the
voice decision category and the count of rooms offering temporary
controls without recording the words, room references or model reply
in the request event.

The phone resolves
exclusions, collects readings and offers operations for eligible rooms.
The planner can use `all_eligible_rooms` to apply one temporary adjustment
to that set. The Worker expands it to individual targets. Named room plans
can also cover the offered rooms, with a single step per target. Existing
payload size checks still apply. A phone connected to an older Worker
declines incomplete whole-home proposals before dispatch.

For a voice theme, a hub offering `preview_room_scene_draft` can audition
an unsaved scene. The model chooses two to four distinct
RGB colors and a brightness. The Worker rotates the starting color by
eligible room. The phone builds the scene definition locally. The hub
cycles the palette across independently controlled lights, while grouped
outputs can show one color. A specific single color uses `set_room_color`.
These trials do not save a scene or replace a room's Mood binding.

When the Worker advertises `timed_previews` and the hub supports
`duration_seconds` for scene drafts, colors and time shifts, the phone
opts into timed voice previews. The model honors an explicit length from
1 second through 24 hours. Otherwise it estimates the activity length
and uses 30 minutes when context is sparse. A time shift describes the
look independently of its duration. Each room in a whole-home request
receives the same duration. The local planner shows the duration and
never starts a timer.

The phone sends `timed_previews: false` for a known older hub, which keeps
the one-minute preview. An earlier voice client omits the flag and forwards
a generated draft as `chat-<plan UUID>`. For these clients only, the Worker
removes the timer from the strict palette arguments and creates a UUIDv8
starting with `d` and five hexadecimal digits of seconds. For example,
`d00e10` represents one hour. The remaining 98 random bits keep plans
distinct. The phone still prepares and claims the entire ID. The hub only
reads this hint on a temporary draft and gives an explicit duration priority.
Ordinary UUIDv4 plans, older hubs and older phones' single-colour and time
shift commands keep their original one-minute default. No lookup service or
additional network request is needed.

The hub rechecks preview ownership before sending periodic output, including
work queued before a preview started. One hub timer wakes for the next due
trial. The scheduler also checks expiry. Both check the trial ID before
restoring current output so an older timer cannot undo a newer command.

The phone checks the expanded room set, arguments and ownership, then
prepares and claims the temporary steps as a batch. Each room keeps its own
digest, single-use claim and receipt. Cloud validation is atomic. Physical
commands can still fail independently. Siri says “Done” when all dispatched
commands are accepted, and reports incomplete delivery. The phone never
repeats commands whose results are unknown. Worker logs summarize
room acknowledgements and fresh readings separately. Saved settings still
require review in the app.

## Hub plans and engine evaluations

A Worker that returns `document_plans` at open accepts a projected hub contract with each turn. The phone selects paired plan and apply operations for the current targets and binds household identifiers locally. The model returns strict structured output. The Worker validates nested arguments against each offered operation's schema and the hub computes the preview for native review. On the proposal route, updated clients include the projected `contract` beside `id` and `step`. Existing clients can still submit the original room tuning proposal.

A Worker that advertises `full_configuration` accepts the selected lighting documents and display names by default. The phone identifies the scope of the request, removes account and connection information, and replaces stored IDs with conversation-scoped references. The resident can disable sharing for the conversation. A room lookup with no grounded match receives no names or documents. For scoped requests the model sees the available reads and target names, then may request up to four reads before answering. A scene read can include its name, description, palette and outputs. A room can expose its assigned profile, schedule, scene, room-specific mode defaults, bindings and lamp readings. Each source document is limited to 16 KiB. Each inference consumes one daily allowance reservation.

The durable object retains plan arguments and outcomes for review and recovery. A reviewed change can include a name required by the change. Ordinary read documents, display-name lists, model prose and transcripts stay out of durable progress. Model-reported unsupported requests contribute only an enumerated capability category to the `lighting_engine_backlog` Analytics Engine dataset. The phone and Worker share the lighting-field allowlist in the public control catalog at `GET /a2ui/catalog/v1.json`.

Run `npm run eval` with Node 24+, the Rust toolchain and `OPENAI_API_KEY` in
the environment. The live evaluation uses synthetic rooms and scenes, tests
the v2 planner and grades model behavior against the current hub contract.
The v3 cases cover cloudy-day scope, described rooms, whole-home scenes,
palette design, exclusions, multiple rooms and a synthetic photo.
`RHYTHM_CHAT_MODEL` selects the candidate. `npm run deploy` runs the live
suite before publishing. `npm run deploy -- --dry-run` bundles without
contacting the model or publishing. Pull request tests use fixtures and
require no provider credential.

## Finding a room in conversation

Residents can name a room, describe it, or refer back to the room they just discussed. The phone binds known names to opaque references for execution. When both client and Worker support `room_lookup`, the model can return a short room description such as `kitchen` for “where I cook.” The phone checks that description against the hub’s rooms. A unique match gets a grounded turn with the room’s name, available operations and readings. Each inference uses one request from the chat allowance.

If the room is unclear, the phone offers room choices in chat and resumes the original request when the resident selects one. The model’s lookup hint and the phone’s choices stay out of durable progress. Whole-home and multi-room requests clear the previous room. The review shows the resolved target before a change can be applied.

For one light in a known room, phones and Workers that support `light_choices` can use the `choose_light` outcome. It carries only the room reference. The phone shows the room’s lights and checks the selected light’s capabilities before review. A fixed white temperature uses equal minimum and maximum color temperatures on that light’s adaptive profiles. Group-only lights cannot use separate profile overrides.

In remote chat, `show_lighting_card` can set `selectable` to offer room names, light names or supported white temperatures. A tap sends the selected label as a reply. Persistent changes still require the hub’s plan and owner approval.

Only the current turn shows interactive controls. Unresolved reviews and receipts remain available separately. The phone keeps the last v2 conversation in memory for the same account, home, hub and session. It retains up to 80 text messages and sends at most three completed exchanges with a follow-up. Clear conversation removes this history. Closing the app process also drops the local text cache.

## Creating a whole-home scene

Residents can describe a theme in chat or select **Make a scene**. A Worker that supports scene drafts advertises `scene_drafts` when opening a conversation. For a draft the phone sends the theme with one opaque design target. The model proposes two to four RGB colors and a brightness level. The phone shows swatches and prepares a hub review to save the palette as a new named scene.

Saving leaves the lights as they are. Once the phone verifies the saved definition on the hub, **Use across the home** prepares a separate review for the eligible rooms and their saved Mood bindings. Both steps honor the hub's owner-approval settings. A queued or partial dispatch is reported at that stage. Check outcome can recover a lost save response from the hub catalog.

## Development

Run these commands in this directory with Node 24 or newer.

```sh
npm ci
npm run check
npm test
npm run build
```

The Worker tests exercise real SQLite-backed objects in workerd, including a runtime restart. Account and lighting fixtures exercise authorization, quota, images and competing claims without credentials. Flutter coverage lives in `app/flutter/rhythm_app/test/screens/home_agent_chat_test.dart`.

## Deployment

Set `OPENAI_API_KEY` as a server secret on the Worker and in the Supabase project for room-only chat. Both runtimes default to `gpt-6.2-sol` with low reasoning effort. To override the model, set `RHYTHM_CHAT_MODEL` in both runtimes to an OpenAI Responses API model that supports image input, JSON output and function calling.

Deploy the named account bridge and customer assistant using the repository's Supabase deployment wrapper. Set Worker secrets `SUPABASE_URL` and `SUPABASE_PUBLISHABLE_KEY` to that project's URL and publishable key. Deploy using the local Wrangler dependency and the checked-in Durable Object migration. Set `RHYTHM_LIGHTING_AGENT_URL` in the same Supabase project to `https://api-cf.rhythm.lighting` for Rhythm. The account deletion function uses that setting for erasure.

The app opens `/v2/open` and verifies `inference_provider: openai` before enabling text or photo turns. Older apps can use their room-only OpenAI fallback. Current phones report when the configured assistant is unavailable. Progress, approvals and receipts continue to use the existing `/v1` routes. If the Worker rolls back mid-conversation, the app can still reconcile a reviewed change, and the older Worker rejects incoming v2 inference requests.

Cloudflare handles lighting chat for all eligible signed-in residents by default. The mobile release build can set `RHYTHM_LIGHTING_AGENT_URL` to the same HTTPS origin to connect directly. Other installations discover their configured origin through the account bridge. `PILOT_RESIDENTS` accepts comma-separated authenticated resident UUIDs. `PILOT_PERCENT` enables a stable percentage of residents. Set `ACCEPT_NEW_TURNS=false` to pause inference and execution claims while existing sessions can reconcile receipts or clear their progress. A resident outside the cohort sees assistant unavailability on current phones. Previously released phones may still use their room-only chat. Health checks use `GET /health`. Inspect the UTC quota and aggregate model usage when comparing pilot cost, and use bounded app outcome and latency events for completion and unresolved outcomes.
