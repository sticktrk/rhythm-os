# Account and staff assistant contracts

The account service resolves a resident's homes, membership and hubs. Lighting
control runs on the selected hub. The staff API resolves customer records and
reaches a hub through its active support grant.

| Caller | Entry point | Authority |
| --- | --- | --- |
| Resident app or resident MCP client | `POST /functions/v1/customer-assistant` | The signed-in resident's Supabase access token. The service verifies the user and applies current household membership. |
| Staff console or staff MCP client | `POST /api/assistant/mcp` on the admin API | An enabled staff identity on each request. Hub calls also require the customer's grant and matching live hub identity. Household observations and writes require the admin role. |
| Resident app after hub selection | Selected local or authorized remote hub connection | The app's enrolled device credential. Hub owner approval always uses this route. |
| Hosted lighting chat v3 | Lighting Agent Worker to the managed Remote MCP tunnel | A dedicated hub agent credential issued by an owner. The Worker also checks the resident's active account and membership before each hub request. |

MCP clients use Streamable HTTP, list the tools, and read the contract resource
advertised by the service. The resident app has no account chat: AI Assistant
works on the selected hub, and Settings holds member removal and support-access
revocation. Open the selected hub's assistant in the staff console
for grant-backed diagnostics and hub operations. A missing grant, unsupported
older hub, or unavailable connection is reported at the step that needs it.

## Hub notifications

A hub calls `hub-attention` with its scoped activity upload credential when a
connection or lighting plan needs attention. The service checks the home, hub,
installation and current membership before sending fixed text and opaque
routing IDs to the home’s registered iPhones. It admits six rings per hub in
ten minutes. The phone uses its hub owner credential to read the current
request and decide it. APNs receives neither the match code nor plan details.

## Reviewed changes

Resident previews are bound to a signed-in user, target, installation identity
and resource revision. A review expires after ten minutes. When the phone claims it, the device gets
at least ten more minutes to finish. Confirming any proposed change returns an
awaiting-device receipt. Membership
removal and support revocation run in a locked database transaction only after
the resident approves the reviewed scope in the app.
The app checks the displayed scope and claims the action once. Device operations validate the live hub before dispatch. Text-only reports can be sent while the hub is offline. Cancelling an unclaimed review discards it across the resident’s devices. A repeated confirmation
retrieves the current state. A lost response or interrupted device action
requires checking the result before starting another proposal. Remote provisioning rechecks the reviewed resources under the database locks when it consumes the dispatch permission.

A staff MCP client can prepare a change and request console approval. Its
`staff_apply_plan` call returns `awaiting_console_approval`. The same
administrator opens the selected hub’s pending plan in the staff console,
reviews its scope, and approves it. The console approval endpoint requires an
allowed browser origin and consumes the plan once. The service rechecks the
hub, its installation identity, and any required customer grant before dispatch.

The trusted hub catalog identifies reads that reveal household observations,
including motion evidence. Those reads require an enabled administrator and
the customer’s grant. The staff service filters them from a support operator’s
catalog and the device proxy enforces the same role check on direct requests.

A support grant authorizes the staff service to obtain a short-lived device
session. Revocation also disables automatic regrant from other phones. Remote
setup alone cannot opt a hub back into support. Support tokens are encrypted
on the staff service's existing grant path. The separate owner credential
stays in the resident's device credential store.

Residents review the support report text and diagnostic attachment choice
before submission. The private submission uses the review UUID so its receipt
can be checked against the correct report. An accepted asynchronous bundle
may still be collecting. Sign-in, password recovery, billing and account
deletion are handoffs to the resident.

## Model and telemetry boundary

The mobile AI Assistant opens from the gear menu or Rhythm Pro. The Worker
advertises `remote_mcp_chat` at `POST /v2/open` when v3 is available. The app
then uses the v3 chat for the selected installation. This path requires a
managed tunnel, Remote MCP and an owner-issued assistant credential. The
Worker anchors the destination in Supabase's protected hub record and checks
live membership before every hub call. It stores the scoped credential
encrypted. The owner credential stays in the app's device credential store.

The Worker uses the Cloudflare Agents SDK to store chat text, normalized
photos, model tool calls and tool results in the conversation's SQLite Durable
Object. Closing the screen leaves the turn running and the app reloads the
conversation on reopen. Chat expires after seven days of inactivity. Clear chat erases its Worker conversation and detaches
its credential. Account deletion queues the same erasure for every indexed
conversation. Hub revocation ends the credential's authority on the next hub
call. Account or membership removal also prevents the next hosted hub call.

The hosted v3 assistant discovers tools and guidance from the hub at runtime.
The model resolves rooms and exclusions using hub evidence. A hub preview
describes the pending change. The app loads the hub's review with the owner
credential and sends the owner's decision to the hub. The Worker reads the
hub's receipt and adds its outcome to the conversation. It distinguishes
approval and dispatch from physically observed results.

The Worker calls the OpenAI Responses API with provider response storage
disabled. Requests can include resident chat text, photos, offered operations,
room and scene names, device descriptions and hub readings. When enabled, AI
Gateway logs those request and response payloads with account and turn IDs,
usage and duration. Workers Logs carry structured request, turn and plan
outcomes. The app's product analytics carry bounded outcome and latency
fields. Gateway logs follow the gateway's retention and deletion settings
independently of clear chat and account erasure.
[Resident lighting agent](../../cloud/lighting-agent/README.md)

Released v2 clients continue to resolve scope on the phone and send scoped
messages, selected names and lighting data according to their sharing setting.
Their Worker object retains plan progress and their phone holds the
transcript. The room-only account function serves existing compatible clients
with recent messages and projected room values. It does not call the hub.

Both the Worker and room-only Edge Function use the server secret
`OPENAI_API_KEY` and default to `gpt-6.2-sol`. Set `RHYTHM_CHAT_MODEL` to
evaluate and deploy a compatible OpenAI Responses model. Apply the lighting
chat usage migration before deployment. The shared daily allowance is charged
once per accepted v3 turn and once per v2 model call. The database keeps one
counter per account and deletes it with the account.

An external MCP client chooses and operates its own model. The account MCP
response projection exposes opaque IDs, enumerated roles and outcomes, boolean
flags, normalized timestamps and published guidance. The staff projection uses
operator-scoped references and summarized diagnostic categories. Display names,
addresses, report text, raw log lines, household motion history, auth secrets
and signed URLs stay outside these cloud MCP results. Users of external clients
control what they type into their own prompts. A direct hub MCP connection can
return local room names and device evidence for setup. Configure a trusted
client when granting direct hub access.

Apply the Supabase migration before deploying the customer assistant and the
updated support-grant and remote-bootstrap functions. The admin API, app and
hub can discover support independently. Existing customers can continue using
their established local and remote controls while versions differ.

[Cloud coverage ledger](cloud-assistant-coverage.tsv) ·
[Hub contract](light-assistant-contract.md) ·
[Staff API](../../admin-api/README.md)
