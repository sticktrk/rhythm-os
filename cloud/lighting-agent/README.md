# Resident lighting agent

Flutter discovers this Worker through the authenticated `lighting-agent-access` Edge Function. The phone resolves household names to scoped references and handles hub previews, approval, execution and readback. The Worker holds the public Supabase key. Supabase verifies the resident, the selected installation and membership on each request and reserves the existing daily lighting-chat allowance before inference.

The Cloudflare Agents SDK stores bounded progress in a SQLite Durable Object for each resident and installation. Clearing the conversation rotates its session and opaque target references. Concurrent phones share the same reviewed plan. Each step has one execution claim. A lost acknowledgement can be inspected from either phone. Read progress using `POST /v1/status` after reconnecting. Account deletion queues erasure through a resident-owned object index. Inactivity expires progress after seven days.

OpenAI GPT-6.2 Sol powers lighting conversations, room lookup, scene palettes and photo interpretation through the Responses API. The Worker sends recent messages, selected display names and relevant lighting readings with `store: false`. For optional JPEGs sent to `POST /v2/photo`, it decodes and re-encodes the image before including it in the same request. The phone holds the transcript, and the conversation object stores structured outcomes. [OpenAI model details](https://developers.openai.com/api/docs/models/gpt-6.2-sol)

## Hub plans and engine evaluations

A Worker that returns `document_plans` at open accepts a projected hub contract with each turn. The phone selects paired plan and apply operations for the current targets and binds household identifiers locally. The model returns strict structured output. The Worker validates nested arguments against each offered operation's schema and the hub computes the preview for native review. On the proposal route, updated clients include the projected `contract` beside `id` and `step`. Existing clients can still submit the original room tuning proposal.

A Worker that advertises `full_configuration` accepts the selected lighting documents and display names by default. The phone identifies the scope of the request, removes account and connection information, and replaces stored IDs with conversation-scoped references. The resident can disable sharing for the conversation. A room lookup with no grounded match receives no names or documents. For scoped requests the model sees the available reads and target names, then may request up to four reads before answering. A scene read can include its name, description, palette and outputs. A room can expose its assigned profile, schedule, scene, room-specific mode defaults, bindings and lamp readings. Each source document is limited to 16 KiB. Each inference consumes one daily allowance reservation.

The durable object retains plan arguments and outcomes for review and recovery. A reviewed change can include a name required by the change. Ordinary read documents, display-name lists, model prose and transcripts stay out of durable progress. Model-reported unsupported requests contribute only an enumerated capability category to the `lighting_engine_backlog` Analytics Engine dataset. The phone and Worker share the lighting-field allowlist in the public control catalog at `GET /a2ui/catalog/v1.json`.

Run `npm run eval` with a Worker-compatible Node installation, the Rust workspace toolchain, and `OPENAI_API_KEY` in the environment. The live suite offers the installed hub contract to the production planner, executes accepted plans in a synthetic two-room home and grades simulated brightness and colour, room isolation, motion and Off preferences, mode transitions, scene holds, selection of saved scenes by their configured outputs, lamp-level Home Assistant diagnosis and unsupported requests. Use `RHYTHM_CHAT_MODEL` to evaluate an alternate model. Run `npm run deploy` to publish the Worker with the evaluated model. For the checked-in default, this command verifies trusted workflow evidence. For a model override it also runs the live suite locally before uploading. `npm run deploy -- --dry-run` bundles without contacting the model provider. The public repository’s Lighting evaluations workflow runs on trusted master changes to the prompt, model settings, guidance, controls and grading inputs. Configure its repository secret `OPENAI_API_KEY`. A successful workflow records the tested inputs on the source commit. The appliance publisher and the Google Play upload verify that record for their release revision. TestFlight uploads do not, so a pull request can be tried on a phone before it merges. Building locally and running pull request tests use fixtures without a provider credential.

## Finding a room in conversation

Residents can name a room, describe it, or refer back to the room they just discussed. The phone binds known names to opaque references for execution. When both client and Worker support `room_lookup`, the model can return a short room description such as `kitchen` for “where I cook.” The phone checks that description against the hub’s rooms. A unique match gets a grounded turn with the room’s name, available operations and readings. Each inference uses one request from the chat allowance.

If a room is needed and the request is unclear, the phone asks for a name or number in chat and resumes the original request. The model’s lookup hint and the phone’s numbered room list stay out of durable progress. Whole-home and multi-room requests clear the previous room. The review shows the resolved target before a change can be applied.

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
