const $ = (selector) => document.querySelector(selector);
const phrase = $("#phrase"),
  run = $("#run"),
  output = $("#decision");
const active = $("#active"),
  history = $("#runs");
const roomIcons = [
  "M3 3v5a3 3 0 0 0 6 0V3M6 3v18M19 21V3c-4 2-5 6-5 10h5",
  "M5 10V7a3 3 0 0 1 3-3h8a3 3 0 0 1 3 3v3M7 14v-2a2.5 2.5 0 1 0-5 0v5a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-5a2.5 2.5 0 1 0-5 0v2H7M5 19v2m14-2v2",
  "M2 15h20M4 15a8 8 0 0 1 16 0M12 7V4m-2 0h4M4 19h16",
  "M3 4h18v13H3zM8 21h8m-4-4v4",
  "M2 20V5m0 12h20v3m0-3v-5a3 3 0 0 0-3-3h-8v8M2 13h9M8 9a2 2 0 1 1-4 0 2 2 0 1 1 4 0",
  "M3 22V2h18v20M3 2l5 5h8l5-5M8 7v10l-5 5m13-15v10l5 5M8 17h8",
  "M2 12h20M3 12v3a4 4 0 0 0 4 4h10a4 4 0 0 0 4-4v-3M5 12V6a3 3 0 0 1 6 0M9 7h4M6 19v2m12-2v2",
  "M2 21h20M5 21V4h14v17M8 21V5l8-2v18M13 13h.5",
  "M2 20v-6h20v6M4 14V6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v8M6 14v-4h5v4m2 0v-4h5v4M2 18h20",
  "M12 6C9 4 6 4 2 4v14c4 0 7 0 10 2 3-2 6-2 10-2V4c-4 0-7 0-10 2v14",
  "M4 3h16v18H4zM4 8h16M7 5.5h1m8 0h1M16 14.5a4 4 0 1 1-8 0 4 4 0 1 1 8 0",
  "M2 20V9l10-6 10 6v11M5 20V10h14v10M5 13h14M5 17h14",
  "M3 9h18a9 9 0 0 1-18 0M3 9a6 6 0 0 1 6-6v6M5 20l3-3m11 3-3-3M3 19q9 5 18 0",
  "M12 21V10m-4 11h8M2 10a11 11 0 0 1 20 0H2M12 4c-2 1-3 3-4 6m4-6c2 1 3 3 4 6",
  "M2 7h5v5h5v5h5v4h5M4 21h6M12 3l9 9m0-5v5h-5",
  "M2 12l10-9 10 9M5 10v11h14V10M9 21v-8h6v8",
];
const bulb = "M9 18h6m-5 3h4m-5-6c0-2-3-2-3-6a6 6 0 0 1 12 0c0 4-3 4-3 6H9";
const icon = (path) => {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  const line = document.createElementNS(svg.namespaceURI, "path");
  line.setAttribute("d", path);
  svg.append(line);
  return svg;
};
function element(tag, text, className = "") {
  const node = document.createElement(tag);
  node.className = className;
  node.textContent = text;
  return node;
}

function durationLabel(seconds) {
  return [
    [Math.floor(seconds / 3600), "hour"],
    [Math.floor(seconds / 60) % 60, "minute"],
    [seconds % 60, "second"],
  ].filter(([n]) => n).map(([n, unit]) => n + " " + unit + (n === 1 ? "" : "s")).join(" ");
}

function action({ operation, arguments: args }) {
  switch (operation) {
    case "control_room_power":
      return { on: "Turn on", off: "Turn off", hard_off: "Turn fully off" }[args.power];
    case "adjust_room_brightness":
      return (
        (args.delta_percent < 0 ? "Dim by " : "Brighten by ") +
        Math.abs(args.delta_percent) +
        " points"
      );
    case "adjust_room_warmth":
      return "Set warmth to " + args.kelvin + " K";
    case "preview_room_scene_draft":
      return "Temporary scene";
    case "set_room_color":
      return (
        "Preview #" +
        [args.red, args.green, args.blue]
          .map((v) => v.toString(16).padStart(2, "0"))
          .join("")
          .toUpperCase()
      );
    case "try_room_offset":
      return (
        "Preview " +
        Math.abs(args.offset_minutes) +
        " min " +
        (args.offset_minutes < 0 ? "earlier" : "later")
      );
    default:
      return operation;
  }
}

let config,
  selected,
  busy = false;
function palette(step) {
  if (step?.operation === "set_room_color") return [action(step).slice(-7)];
  if (step?.operation !== "preview_room_scene_draft") return [];
  return [1, 2, 3, 4].map((i) => step.arguments["color_" + i]).filter(Boolean);
}
function swatches(colors, labels) {
  const strip = element("div", "", "swatches");
  for (const hex of colors) {
    const swatch = element("span", labels ? hex : "");
    swatch.style.setProperty("--swatch", hex);
    swatch.title = hex;
    strip.append(swatch);
  }
  return strip;
}
function showRooms(result) {
  const mapped = new Map(
    (result?.turns.at(-1)?.decision.steps ?? []).map((s) => [result.rooms[s.target], s]),
  );
  $("#rooms").replaceChildren(
    ...config.rooms.map((name, i) => {
      const on = i < Number(active.value);
      const room = element("div", "", "room");
      room.classList.toggle("active", on);
      room.classList.toggle("target", mapped.has(name));
      const step = mapped.get(name);
      const colors = palette(step);
      room.title = [name, on ? "Active" : "Standby", step && action(step), ...colors]
        .filter(Boolean)
        .join(" · ");
      room.setAttribute("aria-label", room.title);
      room.append(icon(roomIcons[i]), element("span", name));
      if (colors.length) {
        room.classList.add("colored");
        room.style.setProperty("--tone", colors[0]);
        room.append(swatches(colors, false));
      }
      return room;
    }),
  );
}

function showRaw(open) {
  $("#raw").hidden = !open;
  output.hidden = open;
  $("#json").textContent = open ? "Summary" : "View JSON";
  $("#copy").textContent = "Copy JSON";
}
function reset(
  title = "Ready to test",
  detail = "Run a command to see the proposed lighting change and which rooms it targets.",
) {
  selected = null;
  showRaw(false);
  $("#json").hidden = true;
  $("#raw pre").textContent = "";
  output.className = "idle";
  output.replaceChildren(icon(bulb), element("h3", title), element("p", detail));
  if (config) showRooms();
  history.querySelector("[aria-current]")?.removeAttribute("aria-current");
}
function stat(label, value) {
  const line = element("div", "", "stat");
  line.append(element("span", label), element("strong", value));
  output.append(line);
}
function show(result, row) {
  history.querySelector("[aria-current]")?.removeAttribute("aria-current");
  showRaw(false);
  output.replaceChildren();
  selected = result;
  phrase.value = result.command;
  active.value = result.active;
  row.setAttribute("aria-current", "true");
  showRooms(result);
  $("#json").hidden = false;
  $("#raw pre").textContent = JSON.stringify(result, null, 2);
  output.className = "";
  const last = result.turns.at(-1);
  const steps = last?.decision.steps ?? [];
  const groups = new Map();
  for (const step of steps) {
    const label = action(step);
    if (!groups.has(label)) groups.set(label, []);
    groups.get(label).push(result.rooms[step.target]);
  }
  const scope = last?.turn.targets.filter((t) => t.included && t.ref.startsWith("r_")) ?? [];
  const ops = new Set(steps.map((s) => s.operation));
  const eligible = scope.filter((t) => t.tools.some((op) => ops.has(op)));
  const missing = eligible.filter((t) => !steps.some((s) => s.target === t.ref));
  if (result.error) {
    output.append(element("h3", "Planner error"), element("p", result.error));
  } else if (!steps.length) {
    output.append(element("h3", "No lighting action"));
  } else {
    for (const [label, names] of groups) {
      output.append(element("div", label, "value"));
      if (groups.size > 1) output.append(element("p", names.join(", ")));
    }
    if (steps.every((s) => s.operation === "preview_room_scene_draft")) {
      const colors = [...new Set(steps.flatMap(palette))];
      const levels = [...new Set(steps.map((s) => s.arguments.brightness_percent + "%"))];
      output.append(swatches(colors, true));
      stat("Brightness", levels.join(", "));
    } else if (groups.size === 1) {
      const values = Object.entries(steps[0].arguments).map(([key, value]) => key + "=" + value);
      output.append(element("code", steps[0].operation + "(" + values.join(", ") + ")"));
    }
    const durations = new Set(steps
      .filter((s) => ["preview_room_scene_draft", "set_room_color", "try_room_offset"].includes(s.operation))
      .map((s) => durationLabel(s.arguments.duration_seconds ?? 60)));
    if (durations.size) stat("Duration", [...durations].join(", "));
    stat("Rooms targeted", steps.length + " of " + scope.length);
    if (eligible.length < scope.length)
      stat("Ineligible for this change", scope.length - eligible.length);
    if (missing.length && scope.length === config.rooms.length) {
      output.append(element("p", missing.length + " eligible rooms have no step.", "warning"));
    }
  }
  if (result.text && !result.error) {
    output.append(
      element("p", last ? "Model response" : "Room matching", "label"),
      element("p", result.text),
    );
  }
  const calls = result.turns.length;
  output.append(
    element(
      "div",
      result.model +
        "  ·  " +
        (result.ms / 1000).toFixed(2) +
        " s  ·  " +
        (calls ? calls + (calls === 1 ? " turn" : " turns") : "Stopped before a decision"),
      "meta",
    ),
  );
}
function remember(result) {
  const row = element("button", "", "run");
  const count = result.turns.at(-1)?.decision.steps.length ?? 0;
  row.append(
    element("span", result.command),
    element("span", result.active + " active"),
    element("span", result.error ? "Error" : count + (count === 1 ? " room" : " rooms")),
  );
  row.addEventListener("click", () => {
    if (!busy) {
      show(result, row);
      $("#form").scrollIntoView({ block: "nearest" });
    }
  });
  history.prepend(row);
  if (history.childElementCount > 12) history.lastChild.remove();
  $("#history").hidden = false;
  show(result, row);
}

$("#form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const command = phrase.value.trim();
  if (!config || busy || !command) return;
  busy = true;
  run.disabled = phrase.readOnly = active.disabled = true;
  $("#run span").textContent = "Running…";
  reset("Planning…", "Checking room scope and interpreting your command.");
  try {
    const response = await fetch("/plan", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Rhythm-Preview": "1" },
      body: JSON.stringify({ command, active: Number(active.value) }),
    });
    const result = await response.json();
    if (!response.ok && !result.error) throw Error();
    remember(result);
  } catch {
    reset("Couldn’t reach the planner", "Check the local server and retry.");
  } finally {
    busy = false;
    run.disabled = phrase.readOnly = active.disabled = false;
    $("#run span").textContent = "Run";
    phrase.focus();
    phrase.select();
  }
});
$("#examples").addEventListener("click", (event) => {
  if (busy || event.target.tagName !== "BUTTON") return;
  phrase.value = event.target.textContent;
  reset();
  phrase.focus();
});
$("#json").addEventListener("click", () => showRaw($("#raw").hidden));
$("#copy").addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText(JSON.stringify(selected, null, 2));
    $("#copy").textContent = "Copied";
  } catch {
    $("#copy").textContent = "Select the text to copy";
  }
});
active.addEventListener("change", () => reset());
phrase.addEventListener("input", () => {
  if (selected) reset();
});
try {
  config = await (await fetch("/config")).json();
  $("#model").textContent = config.model;
  for (let n = 0; n <= config.rooms.length; n++)
    active.add(new Option(n + " active", n, false, n === config.rooms.length));
  run.disabled = false;
  reset();
} catch {
  $("#model").textContent = "Offline";
  reset("Couldn’t load the sample home", "Restart the server and reload this page.");
}
