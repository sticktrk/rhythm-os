# Account and staff assistant contracts

The account service resolves a resident's homes, membership and hubs. Lighting
control runs on the selected hub. The staff API resolves customer records and
reaches a hub through its active support grant.

| Caller | Entry point | Authority |
| --- | --- | --- |
| Resident app or resident MCP client | `POST /functions/v1/customer-assistant` | The signed-in resident's Supabase access token. The service verifies the user and applies current household membership. |
| Staff console or staff MCP client | `POST /api/assistant/mcp` on the admin API | An enabled staff identity on each request. Hub calls also require the customer's grant and matching live hub identity. Household observations and writes require the admin role. |
| Resident app after hub selection | Selected local or authorized remote hub connection | The app's enrolled device credential. The account service never needs this credential. |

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

The mobile AI Assistant opens from the gear menu or Rhythm Pro. The phone
uses the selected hub’s typed operation route with its verified owner token.
Older hubs may offer the revocable agent transport. The assistant offers a
retry when its hosted session is unavailable. Account settings provide member
removal and support-access revocation. Away from home, agent access requires
an enabled tunnel and Remote MCP.

A conversation starts with a message. The phone resolves room names against
live hub topology. A named room takes priority over the room just discussed.
Opening chat in a home with several rooms leaves the target open. When a
request needs clarification, the resident can reply with a room name or
number in the conversation and continue the original request. General
questions can be answered without a room. The lighting agent hosted on
Cloudflare Workers uses OpenAI for room descriptions, whole-home scene
design and optional photo interpretation.
[Resident lighting agent](../../cloud/lighting-agent/README.md)

When the Worker advertises `full_configuration`, the phone shares the names
and lighting documents relevant to the resident’s request by default. Residents
can disable sharing in the conversation. The phone enforces that choice by
leaving names and documents out of its requests. The Worker checks what it
receives and keeps no sharing preference of its own. With sharing on, the
display names of the targets in scope go with each model call. A lighting
document goes only after the model asks to read that target. Once the phone
resolves the scope, the model can request specific profile, schedule, scene,
room, or device readings. The phone replaces identifiers with session references and includes
only supported lighting fields. The Worker checks field names and identifier
shapes. It passes the text inside an allowed field, such as a scene description,
as written. Model calls disable response storage. Durable
progress retains reviewed plan arguments for recovery, which can include a
name needed for the change. Operational metrics and durable progress omit
the read documents, name lists and conversation text. When the engine cannot
express a request, the Worker records its category from a fixed list.

Older Worker clients send their supported coarse room readings and capabilities.
An earlier client that offers projected setting reads can send those values
after the resident enables sharing. Older phones using the room-only Edge
Function send a resolved room’s numerical and enumerated lighting values and
adjustment types to the authenticated customer assistant function. An unresolved turn offers only conversation and local room
discovery. Up to eight recent messages go to OpenAI with response storage
disabled. Hub identifiers, credentials, inventory and raw readbacks stay on the
phone. Room names typed by the resident can appear in their messages.

A model can propose brightness, warmth, power, color or a curve preview. The
phone validates the arguments, shows the exact target and calls the selected
hub only after a tap. Its receipt distinguishes the hub's target from lamp
readback. The app can undo a preview using the hub-issued trial ID.

Both the Worker and room-only Edge Function use the server secret
`OPENAI_API_KEY` and default to `gpt-6.2-sol`. A deployment can set
`RHYTHM_CHAT_MODEL` in both runtimes to use another OpenAI Responses API model
with image input, JSON output and strict function calling. Apply the lighting chat usage migration
before deployment. The free preview allows 60 model requests per resident per
UTC day. The database keeps one counter per account and deletes it with the
account. Closing chat discards its transcript.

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
