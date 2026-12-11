// /preset for pi: switch the session to a preset's routes, and stamp the active
// preset's model onto subagent launches. presets.json is rendered from agents/pi.toml;
// pi-subagents honours frontmatter `model:`, but frontmatter is static and cannot
// follow a runtime switch, so the route rides pi's tool_call hook instead.
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

// The custom entry type the choice is persisted under; pi keeps custom entries out
// of model context and out of the LLM's view of the session.
const PRESET_ENTRY = "lean-preset";

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

// presets.json sits at pi's agent root while this file's own depth depends on how
// pi discovered it, so walk the plausible depths. `presetsFileFound` separates a
// file that is missing or unreadable from one that carries no preset: a host with
// no pi account renders an empty table, and that is not a warning.
let presetsFileFound = false;

function loadPresets(extDir) {
  for (let up = 0; up < 3; up += 1) {
    const file = readJson(join(extDir, ...Array(up).fill(".."), "presets.json"));
    if (!file || typeof file !== "object") continue;
    presetsFileFound = true;
    const presets = Object.fromEntries(
      Object.entries(file).filter(([, routes]) => routes && typeof routes === "object" && Object.keys(routes).length > 0),
    );
    if (Object.keys(presets).length > 0) return presets;
  }
  return {};
}

// "provider/model:thinking"; model ids may themselves contain "/".
function splitRoute(route) {
  const slash = route.indexOf("/");
  const provider = slash < 0 ? "" : route.slice(0, slash);
  const rest = slash < 0 ? route : route.slice(slash + 1);
  const colon = rest.lastIndexOf(":");
  if (colon < 0) return { provider, model: rest, thinking: "off" };
  return { provider, model: rest.slice(0, colon), thinking: rest.slice(colon + 1) };
}

export default function leanPreset(pi) {
  const presets = loadPresets(dirname(fileURLToPath(import.meta.url)));
  const names = Object.keys(presets);
  let ctx = null;
  let active = null;
  let ambiguous = false;
  let persisted = null;

  const thinkingLevel = () => ctx?.thinkingLevel ?? pi.getThinkingLevel?.() ?? "off";

  // An unrecoverable route match is a guess about the provider and the cost, and a
  // guessed route is worse than the caller's own default.
  const routeFor = (role) => {
    const route = typeof role === "string" && active && !ambiguous ? presets[active]?.[role] : undefined;
    return typeof route === "string" ? route : undefined;
  };

  const routeRef = (route) => {
    const parsed = splitRoute(route ?? "");
    return parsed.model ? `${parsed.provider}/${parsed.model}` : "";
  };

  // The last persisted choice wins, which is what makes the newest /preset the one a
  // resumed session comes back on, and the only thing that can tell two presets
  // sharing one orchestrator route apart.
  function restorePreset() {
    persisted = null;
    try {
      for (const entry of ctx?.sessionManager?.getEntries?.() ?? []) {
        if (entry?.type === "custom" && entry.customType === PRESET_ENTRY && names.includes(entry?.data?.name)) persisted = entry.data.name;
      }
    } catch {
      /* ledger unreadable: nothing to restore */
    }
  }

  // pi has no notion of a preset, so recover it from the orchestrator route: exact
  // model + thinking wins, a model-only match keeps the label honest when the
  // thinking level has been nudged away from the preset's own level.
  function resolveActive() {
    const ref = ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : "";
    if (!ref) {
      active = null;
      return;
    }
    if (persisted && routeRef(presets[persisted]?.orchestrator) === ref) {
      active = persisted;
      ambiguous = false;
      return;
    }
    let byModel = null;
    let byThinking = null;
    let matches = 0;
    for (const name of names) {
      if (routeRef(presets[name].orchestrator) !== ref) continue;
      matches += 1;
      byModel ??= name;
      if (splitRoute(presets[name].orchestrator ?? "").thinking === thinkingLevel()) byThinking ??= name;
    }
    active = byThinking ?? byModel;
    ambiguous = matches > 1;
  }

  pi.registerCommand("preset", {
    description: "Switch this session and later subagent launches to a preset's routes",
    getArgumentCompletions: (prefix) => {
      const items = names.filter((name) => name.startsWith(prefix ?? "")).map((name) => ({ value: name, label: name }));
      return items.length > 0 ? items : null;
    },
    handler: async (args, commandCtx) => {
      const name = String(args ?? "").trim();
      const routes = Object.hasOwn(presets, name) ? presets[name] : null;
      if (!routes) {
        commandCtx.ui.notify(
          `Unknown preset${name ? ` "${name}"` : ""}. Valid: ${names.join(", ") || "none, presets.json is missing"}`,
          "warning",
        );
        return;
      }
      const route = splitRoute(routes.orchestrator ?? "");
      const model = route.model ? commandCtx.modelRegistry.find(route.provider, route.model) : null;
      if (!model) {
        commandCtx.ui.notify(`Preset "${name}": no model ${route.provider}/${route.model}`, "warning");
        return;
      }
      if (!(await pi.setModel(model))) {
        commandCtx.ui.notify(`Preset "${name}": no credentials for ${route.provider}/${route.model}`, "warning");
        return;
      }
      // Persist before the thinking-level event fires: the footer re-reads the ledger
      // from that listener and would otherwise show the previous preset.
      pi.appendEntry(PRESET_ENTRY, { name });
      pi.setThinkingLevel(route.thinking);
      active = name;
      persisted = name;
      ambiguous = false;
      commandCtx.ui.notify(`Preset ${name}: ${routes.orchestrator}`, "info");
    },
  });

  pi.on("tool_call", async (event) => {
    if (event?.toolName !== "subagent") return;
    const input = event.input;
    // Calls that already name a model keep it; action calls manage existing runs
    // and workflow runs carry no single role, so neither gets a route.
    if (!input || typeof input !== "object" || input.model || input.action || input.workflow) return;
    const route = routeFor(input.agent);
    if (route) input.model = route;
  });

  pi.on("session_start", async (_event, startCtx) => {
    ctx = startCtx;
    restorePreset();
    resolveActive();
    if (!presetsFileFound) startCtx.ui.notify("lean-preset: no presets.json, /preset has nothing to switch to", "warning");
  });

  for (const event of ["model_select", "thinking_level_select"]) {
    pi.on(event, async (_event, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      resolveActive();
    });
  }
}
