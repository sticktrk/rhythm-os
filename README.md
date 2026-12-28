<p align="center">
  <img src="os/install/addon/logo.png" alt="Rhythm OS" width="160">
</p>

<h1 align="center">Rhythm OS</h1>

<p align="center">
  <strong>Light done right.</strong><br>
  An open-source lighting engine that gives every room the right light, all day, with nothing to configure.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-blue.svg" alt="License"></a>
  <a href="https://github.com/sticktrk/rhythm-os/actions/workflows/ci.yml"><img src="https://github.com/sticktrk/rhythm-os/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://apps.apple.com/us/app/rhythm-lighting/id6758312802"><img src="https://img.shields.io/badge/App%20Store-Rhythm%20Lighting-black?logo=apple" alt="App Store"></a>
  <a href="https://discord.gg/8DXG3WjA"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Discord"></a>
  <a href="https://rhythm.lighting/rhythm-os">rhythm.lighting/rhythm-os</a>
</p>

---

Your home is already talking in light. It is just saying the wrong thing at 11pm.

You have felt it: wired at midnight, mornings that start slow, a living room that feels like an office at nine at night. You can feel wrong light. You should not have to spec right light.

Rhythm OS is the interpreter. It runs one continuous curve for the whole day, sun by day and fire at night, and keeps every light in the house on it. Clear in the morning. Warm in the evening. Low when it is time to let go. Out of the box, every room already knows what to say.

<p align="center">
  <img src="docs/images/app-rooms.png" alt="Rhythm app: every room on the day's curve, with Soften, Boost and Reset at the top" width="300">
</p>

## Not another scene menu

Home Assistant, Homey, and Hubitat are excellent at giving you control: sixteen million colors, scenes, schedules, automation rules. That hands the hardest question to the person least equipped to answer it. What light do you actually want at 7:40 on a Tuesday evening?

Rhythm ships the answer instead.

- **One day, one curve.** No modes, no scene names, no timers. The day is the interface.
- **Right when you walk in.** Press a button and the room comes on at the value the curve says it should be right now.
- **Dimming that means something.** Up and down move you along the curve, not to arbitrary percentages.
- **The veto is yours.** Need more light to cook? Take it. No menu, no negotiation. The rhythm picks itself back up when you are done.
- **Local, calm, private, immediate.** The lighting engine and direct controls run in your house. They work without an internet connection or subscription.

## What it looks like

The app is where you meet the default: it shows what your home is saying, and takes the override when life disagrees. Scrub the time simulator to any hour of the day and preview it on the real lights. Like where the evening landed? Absorb it, and the curve remembers.

<p align="center">
  <img src="docs/images/app-room.png" alt="A room: current brightness and color temperature, with Lighting, Bulbs, Motion and Buttons tabs" width="180">
  &nbsp;
  <img src="docs/images/app-lighting.png" alt="Lighting: the Day curve's brightness and color range, Sleep and Low glow layers, and the time simulator" width="180">
  &nbsp;
  <img src="docs/images/app-presets.png" alt="Presets: schedules, alarm, a wake/sleep button, and per-room wake and sleep presets" width="180">
  &nbsp;
  <img src="docs/images/app-power.png" alt="Power usage: estimated daily kWh from the curve and each room's bulbs" width="180">
</p>

<p align="center"><sub>Screens from the built-in Virtual Experience. Open the app and tap <em>Try a Virtual Experience</em> to walk the same home with no hardware.</sub></p>

## Lighting assistant

Rhythm's optional AI chat uses a cloud model. With Remote access and Remote
MCP enabled on a supported hub, the hosted assistant discovers that hub's
tools and proposes changes. An owner reviews persistent changes in the app.
The hosted chat keeps its transcript so it can reopen where it left off.

Model requests can include chat text, photos, room and scene names, and hub
readings. Deployments that configure AI Gateway retain model requests and
responses in that gateway's private logs under its retention policy.
[Lighting assistant data and deployment](cloud/lighting-agent/README.md)

### Ask Rhythm with Siri

On an iPhone with iOS 16 or later, sign in to Rhythm Lighting, select your
home and connect **AI Assistant**. Say **“Hey Siri, ask Rhythm Lighting.”**
When Siri asks what you’d like, say **“Brighten the living room a little.”**
You can also add the **Ask Rhythm** action to a personal shortcut and fill
in a favorite request. Apple Home and Home Assistant are optional.

Temporary lighting adjustments run without another confirmation. Siri says
“Done” when the hub accepts the commands for all eligible rooms. Individual
lights may still be reporting their state. Siri may ask which room you mean
or require you to unlock your phone. For a lasting change such as “Keep the
living room brighter every evening,” open **AI Assistant** in Rhythm to
review and approve it.

Try “Light the kitchen for cooking dinner” or “Make the house festive for
20 minutes.” With a compatible hub and assistant, Rhythm chooses a duration
from the activity when you leave it out. A quick effect can last a few
minutes, while dinner prep can last an hour. With no other clue, Rhythm
uses 30 minutes. Your requested duration takes priority. The hub keeps the
temporary look through lighting updates and resumes the current schedule
when it ends. A new lighting request can replace the look sooner.

If your app already supports temporary Siri scenes, an updated hub and cloud
assistant can time those scenes. Timing a single colour or a time shift
also requires an app that supports timed previews.

Requests use the same cloud assistant as chat. Hosted chat saves the
conversation and may finish after Siri stops listening. Check AI Assistant
before repeating a request if you missed the result. With phone-executed
chat, the iPhone also needs a reachable hub with verified owner access.

To check a phrase, open **AI Assistant → More options → Siri request log**
on the iPhone handling the request. Tap **Start logging** and keep that
screen open while using Ask Rhythm. Lighting commands still run.
**From Siri** shows the text the shortcut supplied before any trimming.
**To planner** shows each outgoing message. Room names can appear as
private references. If the last word is missing in **From Siri**, it was
already missing when the app received the request.

The log holds up to five requests in memory on that phone. It clears when
you leave the screen, stop logging or reach ten minutes. It records no
audio and makes no additional uploads.

## Works with your lights

Rhythm speaks to whatever you already own, and gives it all one language.

| Your lights | How Rhythm reaches them | Status |
| --- | --- | --- |
| **Philips Hue** | Bridge takeover over the V2 API, including buttons and motion sensors. Bridgeless Hue bulbs directly over Bluetooth. | Shipping |
| **Matter over Wi-Fi** | Rhythm is its own Matter commissioner. Any Wi-Fi Matter bulb, any brand, no extra hub. | Shipping |
| **Matter over Thread** | Same commissioner, through any Thread border router already on your network: a HomePod, an Apple TV, or Home Assistant. | Shipping |
| **Home Assistant** | Any HA light entity: Zigbee, Z-Wave, Wi-Fi. Run Rhythm as an add-on and keep everything else in HA. | Shipping |
| **Bluetooth buttons and sensors** | Shared local BLE runtime with versioned device profiles. | Shipping |
| **Zigbee direct** | Native coordinator crate is designed and on the roadmap. Today, Zigbee reaches Rhythm through Home Assistant. | Planned |

Every bulb is checked against a capability database of known models, so a command is fitted to what that bulb can actually do: its kelvin range, its color gamut, its quirks. Warm-to-cool whites, color bulbs, plain dimmables, strips, switches, motion sensors.

## What the server does

Everything below runs on-box, in Rust, with the same REST and SSE surface on every target. Columns show where each capability is available: the macOS/Linux server, the Raspberry Pi Zero appliance, and the Home Assistant add-on.

| Capability | What it means | Server | Pi Zero | HA add-on |
| --- | --- | :-: | :-: | :-: |
| **The curve** | | | | |
| Solar-shaped day curve | Brightness and color temperature as one continuous function of the sun at your location | ● | ● | ● |
| Pluggable profiles | Day, Sleep, and Low glow ship built in; any shape via the `LightProfileModule` trait | ● | ● | ● |
| Curve-relative dimming | Up and down step along the curve instead of jumping to a percentage | ● | ● | ● |
| Time offset and absorb | Shift a room earlier or later; fold the shift into the curve permanently | ● | ● | ● |
| Minimum brightness floor | A pre-dawn floor so early mornings never start at zero | ● | ● | ● |
| Curve preview and solar context | Read the curve for any time, plus sunrise, sunset, and twilight | ● | ● | ● |
| **Rooms and control** | | | | |
| Rooms and topology | Create, rename, merge rooms; move devices between them | ● | ● | ● |
| Canonical devices and triage | One identity per physical device across hubs; a triage queue for merge decisions | ● | ● | ● |
| Buttons | On, off, toggle, step up and down, hold to dim, sleep, reset. Multi-press sequences on Hue | ● | ● | ● |
| Motion | Motion-triggered rooms with per-room timeouts | ● | ● | ● |
| Override that resumes | Manual brightness or color holds, then the room rejoins the rhythm | ● | ● | ● |
| Day and Sleep modes | Two modes, transitions with triggers and durations, wake and sleep presets per room | ● | ● | ● |
| Scenes | Stored scenes with preview, commit, and whole-home apply with paced dispatch | ● | ● | ● |
| Low glow and power-save | Standby lighting and idle behavior per room | ● | ● | ● |
| Light breaker | One global switch that takes all autonomous control offline | ● | ● | ● |
| Per-device capability fitting | Commands adapted to each bulb's real kelvin range, gamut, and quirks | ● | ● | ● |
| **Lights** | | | | |
| Philips Hue bridge | V2 API, SSE events, buttons, motion, grouped lights | ● | ● | ● |
| Hue Bluetooth bulbs | Direct control, no bridge | ● | ● | ○ |
| Matter commissioning | Wi-Fi bulbs directly; Thread bulbs through any border router on the network. Native CHIP daemon | ● | ● | ● |
| Home Assistant entities | Any HA light, ZHA events | ● | ● | ● |
| Bluetooth buttons and sensors | Shared BLE runtime with versioned device profiles | ● | ● | ○ |
| Bulb Audition | Automated control-profile test with a typed report | ● | ● | ● |
| **Runtime** | | | | |
| REST API + SSE events | Full control and a live event stream on port 54448 | ● | ● | ● |
| Selective state reads | Fetch only the state slice you need, with receipts | ● | ● | ● |
| Non-blocking hub dispatch | Per-hub mailboxes, latest-wins, pacing, timeouts, cooldowns | ● | ● | ● |
| mDNS discovery | Apps find the box on the LAN, no IP typing | ● | ● | ● |
| HA ingress and Supervisor auto-config | Zero-config inside Home Assistant | ○ | ○ | ● |
| **Ownership and safety** | | | | |
| Device claim and auth | The box belongs to one account; API auth middleware | ● | ● | ● |
| Remote access | Tunnel bundled and switchable from the app | ○ | ● | ○ |
| Backup and restore | Whole installation as one file | ● | ● | ● |
| Profile bundle export | Portable profiles, transitions, and power-save settings | ● | ● | ● |
| Factory reset | Back to shipped defaults | ● | ● | ● |
| Over-the-air updates | Beta and stable channels, A/B rootfs slots, fingerprint gate, quiet update window | ● | ● | ○ |
| BLE Wi-Fi provisioning | First-boot setup from the phone, recovery when the network changes | ○ | ● | ○ |
| Debug bundle and flight recorder | One call collects logs and host telemetry for support | ● | ● | ○ |
| Assistant contract | Machine-readable contract and topology for LLM and automation clients | ● | ● | ● |

● available · ○ not on this target. The HA add-on leaves updates, Bluetooth, and remote access to Home Assistant itself.

## Rhythm vs. general-purpose hubs, for lights

Rhythm does one thing. It is not a replacement for Home Assistant, Homey, or Hubitat if you also want to automate your garage door. For lighting alone, this is the difference:

| | Rhythm OS | Home Assistant | Homey | Hubitat |
| --- | --- | --- | --- | --- |
| Circadian light out of the box | Yes, it is the default | Add-on or blueprint, you configure it | Flow you build yourself | Community app, you configure it |
| Configuration required to get right light | None | Significant | Moderate | Moderate |
| Dimming follows the daily curve | Yes | No, percentages | No, percentages | No, percentages |
| Override resumes on its own | Yes, by design | You script it | You script it | You script it |
| Local only, no cloud dependency | Yes | Yes | Partly, cloud-tied | Yes |
| Matter commissioning built in | Yes. Thread via any border router | Yes. Thread via a border router | Yes (Pro) | Yes (C-8 line) |
| Hue buttons and motion, bridge takeover | Yes | Via integration | Via integration | Via bridge integration |
| Runs on | Pi Zero, macOS, Linux, HA add-on | Pi 4 and up, x86 | Homey hardware | Hubitat hardware |
| Device breadth beyond lighting | None | Enormous | Large | Large |

If you already run Home Assistant, you do not have to choose. Install Rhythm as an add-on and let it own the lights.

## Get started in five minutes

**Raspberry Pi Zero appliance.** Flash the image, power it on, and pair it from the app over Bluetooth. It joins your Wi-Fi and finds your lights.

```bash
curl -L https://dl.rhythm.lighting/server/sdcard.img.gz | gunzip > sdcard.img
```

**Home Assistant add-on.** Add the repository in the add-on store, install Rhythm, open it through ingress. It auto-configures from the Supervisor. See [os/install/addon](os/install/addon/README.md).

**macOS or Linux, from source.**

```bash
cargo build -p rhythm-server --release
./os/install/install.sh
```

Then install the [Rhythm app](https://apps.apple.com/us/app/rhythm-lighting/id6758312802). It finds the box over mDNS. To look around before you own any hardware, tap **Try a Virtual Experience** on the first screen for a fully simulated home.

Details for every platform live in [os/install](os/install/) and the [local development quickstart](docs/development.md).

## Dependable on purpose

The benefit of right light is that it is right every time, until your body starts counting on it. That makes reliability doctrine, not a feature bullet.

- **Non-blocking dispatch.** Every hub gets its own mailbox with latest-wins coalescing, pacing, supervised timeouts, and per-target cooldowns. One slow bridge never stalls the house.
- **Over-the-air updates** with A/B root filesystem slots, a fingerprint gate, and a quiet daily update window. A bad update rolls back.
- **Backup, restore, factory reset.** Your whole installation exports as one file. Profiles and transitions travel as a portable bundle.
- **Recovery baked in.** BLE Wi-Fi provisioning, a host flight recorder, and one-call debug bundles when something does go wrong.

## The graduate layer

Most people never open the settings and lose nothing. If you come to speak light yourself, everything is tunable, and tuning feels like tuning an instrument.

- Shape the curve in the designer: wake, peak, wind-down, and the minimum brightness floor before dawn.
- Per-room profiles. A bedroom can run a sleep curve while the kitchen runs the day.
- Day and Sleep modes with configurable transitions and triggers.
- Button bindings for every action: toggle, step along the curve, hold to dim, sleep on and off, reset.
- Motion timeouts per room. Power-save. A light breaker that takes the whole system offline in one switch.
- An energy view that estimates kWh from the curve and your bulb wattage.

## Built to be built on

Rhythm is a layered set of Rust crates with a clean contract at every seam: a REST and SSE API on every target, a pluggable curve engine, a one-crate contract for adding lighting products, and a Dart SDK. Bring your own frontend, your own curve, or your own lights.

Start at [docs/developers.md](docs/developers.md) for the architecture, repository map, local setup, and how to contribute.

## Community

- [Discord](https://discord.gg/8DXG3WjA) for help, setups, and feature discussion.
- [GitHub Issues](https://github.com/sticktrk/rhythm-os/issues) for bugs and requests.
- [rhythm.lighting](https://rhythm.lighting) for the product site.

## License

First-party code is licensed under [Apache-2.0](LICENSE). Third-party components retain their own licenses and attribution notices. See [NOTICE](NOTICE).

---

<p align="center">Light is language. Rhythm makes it fluent.</p>
