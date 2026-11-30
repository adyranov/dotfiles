// Lean footer + /preset for pi: what is running, what it has cost, and which
// preset the next child should use. Routes come from the chezmoi-rendered
// presets.json in pi's agent dir. The tool_call hook stamps the active preset's
// role route onto subagent launches that named no model: pi documents
// tool_call.input as mutable, reaching execution with no re-validation.
//
// Glyph policy: mark the exception, not the norm. Glyphs carry transient state
// and deltas; stable facts (preset, model, cwd, cost, cache %, tok/s) read as
// words. Never two adjacent glyphs (every delta is its own segment, so the
// separator keeps them apart), each one paired with a value or a label, and each
// exactly one terminal cell wide: pi measures ⚡ at two cells and starship's Nerd
// Font branch glyph at zero, so neither earns a place here. Structure glyphs are
// drawn like other structure; the rest share the colour of the fact they mark.
// The set:
//   ⇡ ahead        ⇣ behind         ⎇ branch
//   ✎ changed paths ✚ untracked     ↻ cache held high
//   ⚙ running tool ↻ thinking       ⏸ waiting on the user
//   ⏵ running subagents
//   ⚠ not running inside the nono sandbox
// Colour carries severity, not the glyph: see ROLE. Add a fact with a new glyph
// rather than restyling an existing one.
import { execFile } from "node:child_process";
import { existsSync, readFileSync, readdirSync, unwatchFile, watch, watchFile } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
// pi aliases this specifier for every extension (pi 1.7.0 extensions
// virtual-modules.js), so it resolves in both pi runtimes. Terminals measure a row
// in cells, not in UTF-16 units, and pi's own footer measures the same way.
import { visibleWidth } from "@earendil-works/pi-tui";

// The custom entry type /preset's choice is persisted under; pi keeps custom
// entries out of model context and out of the LLM's view of the session.
const PRESET_ENTRY = "lean-preset";
const ANSI = /\u001b\[[0-9;]*m/g;

const FALLBACK_SUBAGENT_LIMIT = 3;
// Git is the only command the footer runs. Coalesce bursts of events into one
// call, and never poll: outside agent events, wait half a minute between them.
const GIT_DEBOUNCE_MS = 250;
const GIT_MIN_GAP_MS = 30_000;
const GIT_TIMEOUT_MS = 2000;
const PATH_MAX = 40;
const SEP = " · ";
// Smallest gap the two groups on a row may share; below it they read as one run.
const MIN_GAP = 2;
const CONTEXT_WARNING = 70;
const CONTEXT_ERROR = 85;
// Cache hit rate steps once out of structure and once more to warning, no
// further, and steps up out of structure once the other way: a rate this high is
// the one number here that is good news, so it earns a colour and the ↻.
const CACHE_TEXT = 50;
const CACHE_WARNING = 20;
const CACHE_HIGHLIGHT = 80;
// Generation speed is averaged over the last few assistant messages: enough to
// ride out one long answer, short enough that a stalling endpoint shows up at once.
const RATE_WINDOW = 3;
const RATE_MIN_MS = 250;
// A child spends its whole prompt in a prefill burst that is output-free work, so
// its rate needs four times the span the main generation rate needs before a
// delta reads as speed rather than as that burst.
const SUB_RATE_MIN_MS = 1000;
// Live child throughput. pi-subagents rewrites <asyncDir>/<runId>/status.json on
// every update and its bus events carry no tokens, so that file is the one live
// source, watched rather than polled.
const SUB_STATUS_FILE = "status.json";
const SUB_ROOT_PREFIX = "pi-subagents-uid-";
// A sample older than this says nothing about the present: an idle child has to
// read as no rate at all, never as the last rate it produced.
const SUB_SAMPLE_TTL_MS = 10_000;
// Two or three recent samples give an instantaneous rate; more would average the
// run's whole life back into the number.
const SUB_SAMPLE_WINDOW = 3;
// Fallback sampling period for the one run whose fs.watch failed. Slower than the
// watcher, and worth more than a footer that silently stops reporting throughput.
const SUB_POLL_MS = 1000;
// States that still describe work: adopted on resume, kept by the sampler. Any
// other state (complete, failed, cancelled) is history, not a running child.
const LIVE_STATES = new Set(["running", "queued", "paused"]);
// Row 2 is a whole row or nothing: it appears once the segments that say where
// this is, what it has cost, and whether the sandbox guard is missing fit, so a
// narrow terminal reads one row.
const ROW2_REQUIRED_PRIO = 3;
// Entry types whose `usage` pi counts toward session totals, matching pi's own
// footer so cache and cost here do not disagree with the built-in numbers.
const USAGE_ENTRIES = new Set(["usage", "branch_summary", "compaction"]);
const USAGE_MESSAGES = new Set(["assistant", "toolResult"]);

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

// presets.json and the pi-subagents config live at pi's agent root, while this
// file's own depth depends on how pi discovered it, so walk the plausible depths.
function loadRuntime(extDir) {
  for (let up = 0; up < 3; up += 1) {
    const dir = join(extDir, ...Array(up).fill(".."));
    const file = readJson(join(dir, "presets.json"));
    if (!file || typeof file !== "object") continue;
    const presets = Object.fromEntries(
      Object.entries(file).filter(([, routes]) => routes && typeof routes === "object" && Object.keys(routes).length > 0),
    );
    if (Object.keys(presets).length === 0) continue;
    const config = readJson(join(dir, "extensions", "subagent", "config.json"));
    const limit = Number(config?.maxActiveAsyncRunsPerSession);
    return { presets, limit: Number.isInteger(limit) && limit > 0 ? limit : FALLBACK_SUBAGENT_LIMIT };
  }
  return { presets: {}, limit: FALLBACK_SUBAGENT_LIMIT };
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

// Same tiers as pi's built-in footer, so a number means the same thing here.
function formatTokens(value) {
  if (!(value >= 0)) return "0";
  if (value < 1000) return `${value}`;
  if (value < 10_000) return `${(value / 1000).toFixed(1)}k`;
  if (value < 1_000_000) return `${Math.round(value / 1000)}k`;
  if (value < 10_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  return `${Math.round(value / 1_000_000)}M`;
}

// Tail-elide at component boundaries: a cut mid-directory reads as noise, and
// the trailing components are the ones that identify the cwd. A lone component
// is never cut, so the result can exceed PATH_MAX and then drops as a segment.
function shortenPath(path) {
  const home = homedir();
  const parts = (home && path.startsWith(home) ? `~${path.slice(home.length)}` : path).split("/");
  for (let kept = parts.length; kept > 0; kept -= 1) {
    const tail = parts.slice(parts.length - kept).join("/");
    const label = kept === parts.length ? tail : `…/${tail}`;
    if (kept === 1 || visibleWidth(label) <= PATH_MAX) return label;
  }
  return "";
}

// Only the sync counts come from git: "## main...origin/main [ahead 1, behind 2]"
// plus one line per uncommitted path. The branch name stays pi's, which also
// covers worktrees and detached HEAD the way pi reports them.
function parseGitStatus(out) {
  const lines = (out ?? "").split("\n");
  const head = lines[0] ?? "";
  if (!head.startsWith("## ")) return null;
  const ahead = Number(/\bahead (\d+)/.exec(head)?.[1] ?? 0);
  const behind = Number(/\bbehind (\d+)/.exec(head)?.[1] ?? 0);
  const paths = lines.slice(1).filter((line) => line.trim() !== "");
  // Porcelain reports an untracked path as "?? ", which is a different question
  // from a tracked path that changed, so the two counts are kept apart.
  const untracked = paths.filter((line) => line.startsWith("?? ")).length;
  return { ahead, behind, dirty: paths.length - untracked, untracked };
}

function entryUsage(entry) {
  if (USAGE_ENTRIES.has(entry?.type)) return entry.usage;
  if (entry?.type === "message" && USAGE_MESSAGES.has(entry.message?.role)) return entry.message.usage;
  return null;
}

// Colour band: context is the only field allowed to escalate, and only twice.
function bandRole(percent) {
  if (percent == null) return "text";
  if (percent >= CONTEXT_ERROR) return "stop";
  if (percent >= CONTEXT_WARNING) return "caution";
  return "good";
}

// One table: what a footer field means → the pi theme token that paints it, so a
// colour encodes state instead of decorating, and a palette change stays one
// table. The values are pi's own tokens and nothing else: theme.fg() throws on a
// name a theme does not define (pi 1.7.0 theme.js tokenAnsi), which would take
// the footer down, so a palette name or a hex is never emitted as a role. Every
// token here is one pi's theme schema requires of every theme. pi's default
// `system` theme builds these tokens from the terminal's own palette, which is
// the catppuccin_mocha palette starship.toml paints with, so the hues named
// beside each row are what this operator sees and the two surfaces agree. Where
// starship has a hue pi has no token for (peach, lavender, teal) the fact takes
// the nearest one.
const ROLE = {
  structure: "dim", // overlay: labels, separators, the idle state
  text: "text", // body: values that carry no state
  quiet: "muted", // subtext1: what the session has cost
  good: "success", // green: context with room, the branch, cache held (teal)
  caution: "warning", // yellow: context 70+, ✎/✚, sandbox ⚠ (peach)
  stop: "error", // red: context 85+
  sub: "accent", // mauve: the running children
  route: "mdCode", // lavender: the preset and the model it chose
  path: "mdLink", // blue: the cwd
  speed: "syntaxVariable", // sky: how fast tokens arrive
  delta: "syntaxVariable", // sapphire: ⇡/⇣ against the upstream
};

// Roles reach the terminal through pi's theme and nothing else, so no segment
// carries a colour of its own and no escape sequence can reach the width maths,
// which are measured on the plain text.
function paint(theme, role, text) {
  return theme.fg(ROLE[role] ?? ROLE.text, text);
}

// The launcher exports AGENT_SANDBOX=1 when it put pi inside a nono profile
// (executable_agent:681) and a canary-verified nested launch inherits it, so an
// unmarked session is a process holding real credential values. Sandboxed
// sessions draw nothing: absence is the normal state. An agent the launcher ran
// directly on an ephemeral container is unmarked too, and there the credentials
// are real as well, so the mark stays truthful.
function unsandboxed() {
  const marker = process.env.AGENT_SANDBOX;
  return marker === undefined || marker === "";
}

// A rate too low to be structure is worth reading; a rate that low is a problem;
// a rate that high is the win, and the only cache state that earns a glyph.
function cacheRole(rate) {
  if (rate == null) return "structure";
  if (rate >= CACHE_HIGHLIGHT) return "good";
  if (rate >= CACHE_TEXT) return "structure";
  if (rate >= CACHE_WARNING) return "text";
  return "caution";
}

function readLedger(ctx) {
  const totals = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
  try {
    for (const entry of ctx?.sessionManager?.getEntries?.() ?? []) {
      const usage = entryUsage(entry);
      if (!usage) continue;
      totals.input += usage.input ?? 0;
      totals.output += usage.output ?? 0;
      totals.cacheRead += usage.cacheRead ?? 0;
      totals.cacheWrite += usage.cacheWrite ?? 0;
      totals.cost += usage.cost?.total ?? 0;
    }
  } catch {
    /* ledger unreadable */
  }
  return totals;
}

// A segment is { prio, runs: [[themeRole, text], …] }: prio 1 is the fact you
// least want to lose, and every run is whole, so nothing is ever cut mid-word.
// Widths are terminal cells, so a wide cwd, branch or model name costs what the
// terminal actually spends for it.
function segWidth(seg) {
  // The runs of a segment are drawn joined with a space, so the joins count too.
  return visibleWidth(seg.runs.map(([, text]) => text).join(" "));
}

function rowWidth(segs) {
  return segs.reduce((sum, seg) => sum + segWidth(seg), 0) + Math.max(0, segs.length - 1) * SEP.length;
}

function visible(segs) {
  return segs.filter((seg) => segWidth(seg) > 0);
}

function fitRow(segs, width) {
  const kept = visible(segs);
  // Drop one priority step at a time, least important first; the loop ends when
  // the row fits or nothing is left, so it can never run past width.
  for (let worst = Math.max(0, ...kept.map((seg) => seg.prio)); kept.length > 0 && rowWidth(kept) > width; worst -= 1) {
    for (const loser of kept.filter((seg) => seg.prio === worst)) kept.splice(kept.indexOf(loser), 1);
  }
  return kept;
}

function drawRow(segs, theme) {
  return segs
    .map((seg) => seg.runs.map(([role, text]) => paint(theme, role, text)).join(" "))
    .join(paint(theme, "structure", SEP));
}

// One line, two groups: the left group at column 0, the right group ending on the
// last column, spaces the only separator between them (starship's $fill). Both
// groups share SEP, so the two rows still compose as one block.
//
// The right group loses its cheapest facts first until the pair plus MIN_GAP
// fits. Once it is empty the row falls back to a single fitted group rather than
// to a left-only row: the left group is not the important half of row 1, where
// the thinking level is cheaper than the context band, so a left-only row would
// drop the fact you least want to lose. Returns "" when not even the first
// segment fits, which is what omits the row.
function drawGroups({ left, right }, theme, width) {
  const head = visible(left);
  const tail = fitRow(right, width - rowWidth(head) - MIN_GAP);
  if (tail.length === 0) return drawRow(fitRow([...left, ...right], width), theme);
  // The right group only reached here by fitting inside the remaining columns,
  // so this pad should be at least MIN_GAP. It can still go negative when a
  // glyph added width after the fit check (narrow panes, wide glyphs), and a
  // negative repeat throws; clamp instead of guessing which side is wrong.
  const pad = " ".repeat(Math.max(0, width - rowWidth(head) - rowWidth(tail)));
  return `${drawRow(head, theme)}${pad}${drawRow(tail, theme)}`;
}

export default function leanFooter(pi) {
  const { presets, limit } = loadRuntime(dirname(fileURLToPath(import.meta.url)));
  const names = Object.keys(presets);
  let ctx = null;
  let active = null;
  let tui = null;
  let provider = null;
  let totals = readLedger(null);
  // Activity is derived from pi's lifecycle events, never from a timer, so an
  // idle footer costs nothing between events.
  const run = { running: false, tools: new Map(), waiting: false };
  // /preset is state pi does not have: two presets can share one orchestrator
  // route, so the route alone cannot say which one was chosen. The choice is
  // persisted as a custom entry and read back on resume or /reload.
  let persisted = null;
  let ambiguous = false;
  let staleRate = null;
  let git = null;
  let gitTimer = null;
  let gitAt = 0;
  const rates = [];

  const thinkingLevel = () => ctx?.thinkingLevel ?? pi.getThinkingLevel?.() ?? "off";

  const routeFor = (role) => {
    // An unrecoverable route match is a guess about the provider and the cost, and
    // a guessed route is worse than the caller's own default.
    const route = typeof role === "string" && active && !ambiguous ? presets[active]?.[role] : undefined;
    return typeof route === "string" ? route : undefined;
  };

  const routeRef = (route) => {
    const parsed = splitRoute(route ?? "");
    return parsed.model ? `${parsed.provider}/${parsed.model}` : "";
  };

  // The last persisted choice wins, which is what makes the newest /preset the one
  // a resumed session comes back on.
  function restorePreset() {
    persisted = null;
    try {
      for (const entry of ctx?.sessionManager?.getEntries?.() ?? []) {
        if (entry?.type === "custom" && entry.customType === PRESET_ENTRY && names.includes(entry?.data?.name)) persisted = entry.data.name;
      }
    } catch {
      /* ledger unreadable: nothing to restore */
    }
  };

  // pi has no notion of a preset, so recover it from the orchestrator route: exact
  // model + thinking wins, a model-only match keeps the label honest when the
  // thinking level has been nudged away from the preset's own level.
  function resolveActive() {
    const ref = ctx?.model ? `${ctx.model.provider}/${ctx.model.id}` : "";
    if (!ref) {
      active = null;
      return;
    }
    // A persisted choice is the operator's word against any route: balanced and
    // deepseek both run deepseek-v4-pro:high, and only /preset knows which is meant.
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

  // The running-subagent field counts pi-subagents' lifecycle events on pi's
  // shared bus: its background-work registry never sees those runs. Literal event
  // names because a bare specifier from pi's extensions dir has no node_modules
  // ancestor to resolve against. One registration per process, never unsubscribed.
  const running = new Set();
  // Live throughput of the children this session started. Their status files are
  // rewritten atomically — a rename over status.json — which detaches a file-level
  // watcher after the first update (measured on darwin: one event, then silence),
  // so the run *directory* is watched and the logs beside it are filtered by name.
  const subs = new Map();
  const subSamples = [];
  let subRoot = null;

  const subSpent = () => [...subs.values()].reduce((sum, run) => sum + run.spent, 0);
  const subGenerated = () => [...subs.values()].reduce((sum, run) => sum + run.generated, 0);

  // The uid suffix belongs to the runner, not to us, so find the one async root
  // that holds this run and cache it: one scan per session rather than per sample.
  function subRunDir(runId) {
    try {
      if (subRoot && existsSync(join(subRoot, runId))) return join(subRoot, runId);
      for (const entry of readdirSync(tmpdir())) {
        if (!entry.startsWith(SUB_ROOT_PREFIX)) continue;
        const root = join(tmpdir(), entry, "async-subagent-runs");
        if (existsSync(join(root, runId))) {
          subRoot = root;
          return join(root, runId);
        }
      }
    } catch {
      /* no async root to read: the footer simply shows no throughput */
    }
    return null;
  }

  // Only the children still working. A finished step's tokens are history, and
  // summing them would rate the run's whole life instead of its present.
  function sumRunningTokens(status, field) {
    let sum = 0;
    // A hand-edited or half-written status file is not our shape, and a TypeError
    // thrown here reaches pi through the watcher's callback.
    for (const step of Array.isArray(status?.steps) ? status.steps : []) {
      if (step?.status === "running") sum += Number(step.tokens?.[field]) || 0;
    }
    return sum;
  }

  // Two questions, two fields. What the children have spent is every token their
  // running steps have touched, which is the figure the row prints; what they have
  // generated is only the output, which is the one thing a generation rate may
  // measure — a prefill burst spends tens of thousands of input and cache tokens
  // without producing a token of prose, and rating that prints a spend burst as
  // throughput.
  const liveSpent = (status) => sumRunningTokens(status, "total");
  const liveGenerated = (status) => sumRunningTokens(status, "output");

  function sampleSub(run) {
    const status = readJson(join(run.dir, SUB_STATUS_FILE));
    // A status file that says the run is finished outranks the missing lifecycle
    // event — a crashed runner, or a /reload that replayed nothing. Counting it
    // keeps a dead child in the total and keeps its watcher alive forever.
    if (status && !LIVE_STATES.has(status.state)) {
      retireSub(run.id);
      return;
    }
    run.spent = liveSpent(status);
    run.generated = liveGenerated(status);
    // No file yet is not a measurement of zero, and a measurement of zero would
    // anchor the next rate at a total the child never really had.
    if (!status) return;
    const spent = subSpent();
    // A repeated read of one file state is not a new sample, and a drop means a
    // child stopped, which makes the samples before it worthless. Either way the
    // window restarts here, so the rate that follows is only ever live work.
    if (subSamples.length > 0) {
      const last = subSamples[subSamples.length - 1].spent;
      if (spent === last) return;
      if (spent < last) subSamples.length = 0;
    }
    subSamples.push({ at: Date.now(), spent, generated: subGenerated() });
    while (subSamples.length > SUB_SAMPLE_WINDOW) subSamples.shift();
    // Nothing else repaints an idle footer, so a rate would sit there looking live
    // after its samples aged out. One timer per sample, never a poll.
    clearTimeout(staleRate);
    staleRate = setTimeout(() => tui?.requestRender(), SUB_SAMPLE_TTL_MS);
    staleRate.unref?.();
    tui?.requestRender();
  }

  function stopSub(runId) {
    const run = subs.get(runId);
    if (!run) return;
    run.stop();
    subs.delete(runId);
    // Whatever the window measured included this child's spend, which is history
    // now, so the window restarts instead of rating live work with finished work.
    subSamples.length = 0;
  }

  // A child that is finished leaves the count as well as the watchers.
  function retireSub(runId) {
    running.delete(runId);
    stopSub(runId);
    tui?.requestRender();
  }

  function watchSub(runId) {
    const dir = subRunDir(runId);
    if (!dir) return;
    // A rerun of an id replaces its watcher rather than stacking a second one.
    stopSub(runId);
    const controller = new AbortController();
    const statusPath = join(dir, SUB_STATUS_FILE);
    const run = {
      id: runId,
      dir,
      spent: 0,
      generated: 0,
      stop: () => {
        controller.abort();
        // A no-op when fs.watch worked and nothing was ever polled.
        unwatchFile(statusPath);
      },
    };
    subs.set(runId, run);
    const startPolling = () => {
      if (subs.get(runId) !== run) return;
      // fs.watch fails for reasons that say nothing about the run — EMFILE, an
      // unreadable run dir, FSEvents inside a sandbox — and dropping the run then
      // made throughput disappear in silence. One stat per second on one file is
      // worth more than a missing number. This is reached only from a real watch
      // failure, never otherwise, and run.stop() ends it with the run.
      watchFile(statusPath, { interval: SUB_POLL_MS, persistent: false }, () => {
        if (subs.get(runId) === run) sampleSub(run);
      });
    };
    try {
      watch(dir, { persistent: false, signal: controller.signal }, (_event, filename) => {
        if (filename && filename !== SUB_STATUS_FILE) return;
        if (subs.get(runId) === run) sampleSub(run);
      }).on("error", startPolling);
    } catch {
      startPolling();
    }
    sampleSub(run);
  }

  const clearSubs = () => {
    for (const run of subs.values()) run.stop();
    subs.clear();
    subSamples.length = 0;
    subRoot = null;
    clearTimeout(staleRate);
    staleRate = null;
  };

  // A /reload replays no lifecycle events for the runs that outlived it, so the run
  // tree is the only source for the count: one scan per session_start, then the
  // same watcher a live event would have installed.
  function adoptRuns() {
    const session = ctx?.sessionManager?.getSessionFile?.() ?? ctx?.sessionManager?.getSessionId?.();
    let roots;
    try {
      roots = readdirSync(tmpdir());
    } catch {
      return;
    }
    for (const root of roots) {
      if (!root.startsWith(SUB_ROOT_PREFIX)) continue;
      const runs = join(tmpdir(), root, "async-subagent-runs");
      let ids;
      try {
        ids = readdirSync(runs);
      } catch {
        continue;
      }
      for (const runId of ids) {
        const status = readJson(join(runs, runId, SUB_STATUS_FILE));
        if (!LIVE_STATES.has(status?.state)) continue;
        // Without the tag there is no way to tell whose child it was, and adopting
        // another session's run inflates this session's count against its limit.
        if (!status.sessionId || status.sessionId !== session) continue;
        running.add(runId);
        watchSub(runId);
      }
    }
  }

  pi.events.on("subagent:async-started", (payload) => {
    const id = payload?.id;
    // pi-subagents tags runs with `sessionManager.getSessionFile() ?? getSessionId()`
    // (src/shared/session-identity.js:3), so compare the same pair or every
    // started event looks foreign and the count stays at zero.
    const session = ctx?.sessionManager?.getSessionFile?.() ?? ctx?.sessionManager?.getSessionId?.();
    if (typeof id !== "string" || id.length === 0) return;
    // These listeners are bound before the first session_start, so an unknown
    // session id cannot filter yet: accept the payload rather than drop the run.
    if (payload.sessionId && session && payload.sessionId !== session) return;
    running.add(id);
    watchSub(id);
    tui?.requestRender();
  });
  for (const event of ["subagent:async-complete", "subagent:process-terminal"]) {
    pi.events.on(event, (payload) => {
      // The process-terminal proof carries `runId`, not `id`
      // (runs/background/process-terminal.js:24-39), so reading only `id` leaves a
      // crashed runner counted and watched for the rest of the session.
      const id = payload?.id ?? payload?.runId;
      running.delete(id);
      stopSub(id);
      tui?.requestRender();
    });
  }

  // Totals are recomputed by the events that append usage, never by render(),
  // which keeps render() pure on a session whose ledger can be long.
  const refreshTotals = () => {
    totals = readLedger(ctx);
  };

  // pi reports the branch, not the worktree state, so this is the only command
  // the footer runs. Bursts coalesce into one call, only agent events may skip the
  // interval floor, and no timer polls. Failures leave `git` null: the row then
  // shows the branch name alone.
  function refreshGit(force) {
    if (gitTimer) return;
    if (!force && Date.now() - gitAt < GIT_MIN_GAP_MS) return;
    const cwd = ctx?.sessionManager?.getCwd?.();
    if (!cwd || !provider?.getGitBranch?.()) return;
    gitTimer = setTimeout(() => {
      gitTimer = null;
      gitAt = Date.now();
      execFile("git", ["status", "--porcelain=v1", "--branch"], { cwd, timeout: GIT_TIMEOUT_MS }, (error, stdout) => {
        git = error ? null : parseGitStatus(stdout);
        tui?.requestRender();
      });
    }, GIT_DEBOUNCE_MS);
    // A pending fetch must not keep a quitting process alive.
    gitTimer.unref?.();
  }

  const clearGitTimer = () => {
    if (gitTimer) clearTimeout(gitTimer);
    gitTimer = null;
  };

  const activity = () => {
    if (run.waiting) return [["text", "⏸ waiting"]];
    if (run.tools.size > 0) {
      const tools = [...new Set(run.tools.values())];
      const label = tools.length === 1 ? tools[0] : `${tools.length} tools`;
      return [["text", `⚙ ${label}`]];
    }
    if (run.running) return [["text", "↻ thinking"]];
    return [["structure", "idle"]];
  };

  function contextSegs() {
    let usage = null;
    try {
      usage = ctx?.getContextUsage?.() ?? null;
    } catch {
      /* no session yet */
    }
    const window = usage?.contextWindow ?? ctx?.model?.contextWindow ?? 0;
    if (!window) return [];
    const percent = usage?.percent ?? null;
    const used = usage?.tokens ?? null;
    const value = `${used == null ? "?" : formatTokens(used)}/${formatTokens(window)}`;
    const role = bandRole(percent);
    const runs = [["structure", "ctx"], [role, value]];
    if (percent != null) runs.push([role, `(${Math.round(percent)}%)`]);
    return [{ prio: 1, runs }];
  }

  // The raw cache pair is vanity: what a session needs to know is whether the
  // prompt cache is being served, so the row shows the rate over the whole ledger
  // and drops the token counts.
  function cacheSeg() {
    // pi's own footer counts a cache read against everything the request read.
    const read = totals.input + totals.cacheRead + totals.cacheWrite;
    const rate = read > 0 ? (totals.cacheRead / read) * 100 : null;
    const role = cacheRole(rate);
    const value = rate == null ? "?%" : `${Math.round(rate)}%`;
    // ↻ is the mark of the one cache state worth a glyph; the word reads as the
    // norm it is everywhere else.
    const held = role === "good" ? `↻ ${value}` : value;
    return [{ prio: 4, runs: [["structure", "cache"], [role, held]] }];
  }

  // Rolling generation speed. A failing serving endpoint first shows up as
  // slowing turns, and pi's `usage` carries no duration, only the millisecond
  // each assistant request started, so the sample is that stamp to message_end.
  function sampleRate(message) {
    const tokens = message?.usage?.output ?? 0;
    const ms = typeof message?.timestamp === "number" ? Date.now() - message.timestamp : 0;
    // Aborted and failed requests say nothing about speed, and a sub-quarter
    // second sample is scheduling noise rather than throughput.
    if (message?.role !== "assistant" || message.stopReason === "error" || message.stopReason === "aborted") return;
    if (tokens <= 0 || !(ms >= RATE_MIN_MS)) return;
    rates.push({ ms, tokens });
    if (rates.length > RATE_WINDOW) rates.shift();
  }

  function speedSeg() {
    const ms = rates.reduce((sum, sample) => sum + sample.ms, 0);
    const tokens = rates.reduce((sum, sample) => sum + sample.tokens, 0);
    if (ms <= 0 || tokens <= 0) return [];
    return [{ prio: 5, runs: [["speed", `${Math.round(tokens / (ms / 1000))} t/s`]] }];
  }

  // The sub group: how many children run, and — only while a watched status file
  // says so — what the live ones have spent and how fast. One sample, a stale
  // sample or a terminal with no room each draw the count alone: an unknown rate is
  // absent, never estimated, and never reserved a column while it is unknown.
  function subSegs() {
    // A run limit of zero or none means unlimited: show the count, not "0/null".
    // ⏵ marks the exception: it is there because children are running, and the
    // group reads as plain structure the moment they are not.
    const count = `${running.size}${limit ? `/${limit}` : ""}`;
    const segs = [{ prio: 6, runs: [["structure", running.size > 0 ? "⏵ sub" : "sub"], ["sub", count]] }];
    const spent = subSpent();
    if (spent > 0) segs.push({ prio: 6, runs: [["sub", formatTokens(spent)]] });
    const now = Date.now();
    const fresh = subSamples.filter((sample) => now - sample.at <= SUB_SAMPLE_TTL_MS);
    if (fresh.length < 2) return segs;
    const seconds = (fresh[fresh.length - 1].at - fresh[0].at) / 1000;
    const delta = fresh[fresh.length - 1].generated - fresh[0].generated;
    // Output over a full second: shorter spans are prefill bursts and scheduling
    // noise, which is how a lifetime average used to leak back into this number.
    if (seconds * 1000 >= SUB_RATE_MIN_MS && delta > 0)
      segs.push({ prio: 6, runs: [["speed", `${Math.round(delta / seconds)} t/s`]] });
    return segs;
  }

  // The one safety fact: nothing at all while the launcher's sandbox mark is set.
  function sandboxSeg() {
    return unsandboxed() ? [{ prio: 2, runs: [["caution", "⚠"]] }] : [];
  }

  function costSeg() {
    // Cumulative for the whole session ledger, not just the current branch, and
    // never hidden, because a field that disappears makes the row jump: a
    // served or self-hosted session simply reads as a dimmed $0.00.
    const role = totals.cost > 0 ? "quiet" : "structure";
    // pi's own footer reads a subscription flag off modelRuntime, which is not
    // on ExtensionContext, so this stays best-effort and shows nothing when absent.
    const sub = ctx?.modelRuntime?.isUsingSubscription?.(ctx?.model?.provider) === true ? " (sub)" : "";
    return [{ prio: 3, runs: [[role, `$${totals.cost.toFixed(2)}${sub}`]] }];
  }

  // Dirty rides the branch name; ahead and behind are their own segments so no
  // two glyphs ever sit adjacent to one another.
  function worktreeSegs() {
    const branch = provider?.getGitBranch?.() ?? null;
    if (!branch) return [];
    // ⎇ rather than starship's branch glyph, which pi measures zero columns wide;
    // changed and untracked paths are separate runs because they are separate
    // answers to "what should I do about this worktree?".
    const runs = [["good", `⎇ ${branch}`]];
    if (git?.dirty) runs.push(["caution", `✎${git.dirty}`]);
    if (git?.untracked) runs.push(["caution", `✚${git.untracked}`]);
    const segs = [{ prio: 2, runs }];
    if (git?.ahead) segs.push({ prio: 4, runs: [["delta", `⇡${git.ahead}`]] });
    if (git?.behind) segs.push({ prio: 4, runs: [["delta", `⇣${git.behind}`]] });
    return segs;
  }

  function statusSegs() {
    const statuses = provider?.getExtensionStatuses?.();
    if (!(statuses instanceof Map) || statuses.size === 0) return [];
    return [...statuses.entries()]
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([, text], index) => ({
        prio: 6 + index,
        // An extension's status arrives with its own colour, which is both the wrong
        // colour here and a lie about how many columns the text costs.
        runs: [["structure", `${String(text ?? "").replace(ANSI, "").replace(/[\r\n\t]+/g, " ").replace(/ +/g, " ").trim()}`]],
      }));
  }

  // Reading order is the brief's; the numbers are the drop order, so a narrow
  // terminal loses the cheapest fact first and never loses the context band. The
  // left group is anchored, so it holds what identifies the session; everything
  // the row can afford to lose goes right.
  function topRow() {
    return {
      left: [
        // Two presets can share one orchestrator route, so a route-only match is
        // a guess about which was meant: the `?` says so, and /preset clears it.
        { prio: 3, runs: [["route", active ? `${active}${ambiguous ? "?" : ""}` : "no preset"]] },
        { prio: 2, runs: [["route", ctx?.model?.id ?? "no model"]] },
        { prio: 5, runs: [["text", thinkingLevel()]] },
      ],
      right: [
        ...contextSegs(),
        { prio: 4, runs: activity() },
        ...subSegs(),
      ],
    };
  }

  // Reading order of the money row; the numbers are the drop order, so a narrow
  // terminal loses extension chatter, then speed, then the cache rate, then cost,
  // and the sandbox mark is the last thing left standing.
  function bottomRow() {
    const cwd = ctx?.sessionManager?.getCwd?.();
    return {
      left: [
        { prio: 1, runs: [["path", shortenPath(cwd ?? "")]] },
        ...worktreeSegs(),
      ],
      right: [...cacheSeg(), ...speedSeg(), ...costSeg(), ...statusSegs(), ...sandboxSeg()],
    };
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
      pi.setThinkingLevel(route.thinking);
      active = name;
      // Durable state pi does not carry: the newest entry is the choice, and it is
      // the only thing that can tell two presets sharing one route apart.
      persisted = name;
      ambiguous = false;
      pi.appendEntry(PRESET_ENTRY, { name });
      tui?.requestRender();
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
    run.running = false;
    run.tools.clear();
    run.waiting = false;
    running.clear();
    clearSubs();
    // Nothing here may throw before the footer is installed: the run tree is the
    // least important input to this row, and a footer that never rendered shows
    // none of it.
    try {
      adoptRuns();
    } catch {
      /* unparsable run tree: the count simply starts at zero */
    }
    git = null;
    rates.length = 0;
    clearGitTimer();
    refreshTotals();
    restorePreset();
    resolveActive();
    if (names.length === 0) startCtx.ui.notify("lean-footer: no presets.json, /preset has nothing to switch to", "warning");
    if (!startCtx.hasUI) return;
    startCtx.ui.setFooter((instance, theme, footerData) => {
      tui = instance;
      provider = footerData;
      refreshGit(true);
      const unsubscribe = footerData.onBranchChange(() => {
        // A branch flip from another shell is not an agent event, so it obeys the
        // interval floor; the run-completion refreshes are the ones that force.
        refreshGit(false);
        instance.requestRender();
      });
      return {
        dispose: () => {
          unsubscribe();
          clearSubs();
          if (tui === instance) {
            tui = null;
            provider = null;
          }
        },
        // Every field is recomputed from event-driven state; pi's own footer
        // invalidates nothing here either.
        invalidate() {},
        render(width) {
          const lines = [];
          const top = drawGroups(topRow(), theme, width);
          // shortcut: once the terminal is narrower than the context segment
          // (about 18 columns) nothing is legible and the row shows "…" instead
          // of halves; upgrade only if pi ever renders that narrow.
          lines.push(top !== "" ? top : theme.fg("dim", "…"));
          const bottom = bottomRow();
          const required = [...bottom.left, ...bottom.right].filter((seg) => seg.prio <= ROW2_REQUIRED_PRIO);
          if (rowWidth(required) <= width) {
            const line = drawGroups(bottom, theme, width);
            if (line !== "") lines.push(line);
          }
          return lines;
        },
      };
    });
  });

  for (const event of ["model_select", "thinking_level_select"]) {
    pi.on(event, async (_event, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      resolveActive();
      tui?.requestRender();
    });
  }

  // The activity state machine. ui_prompt_start/end are pi's own blocked-on-UI
  // events and the only truthful source for "waiting on the user": no timer and
  // no polling sits behind this row.
  const settle = () => {
    run.running = false;
    run.tools.clear();
    // Usage appends as a run closes, and a commit tends to land with it.
    refreshTotals();
    refreshGit(true);
  };
  const activityState = {
    agent_start: () => {
      run.running = true;
    },
    turn_start: () => {
      run.running = true;
    },
    agent_end: settle,
    agent_settled: settle,
    tool_execution_start: (event) => run.tools.set(event?.toolCallId ?? event?.toolName, event?.toolName ?? "tool"),
    tool_execution_end: (event) => run.tools.delete(event?.toolCallId ?? event?.toolName),
    ui_prompt_start: () => {
      run.waiting = true;
    },
    ui_prompt_end: () => {
      run.waiting = false;
    },
  };
  for (const [event, apply] of Object.entries(activityState)) {
    pi.on(event, async (payload, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      apply(payload);
      tui?.requestRender();
    });
  }

  pi.on("turn_end", async (_event, eventCtx) => {
    if (eventCtx) ctx = eventCtx;
    refreshTotals();
    tui?.requestRender();
  });

  // The other end of a throughput sample. Driven by the message lifecycle, so no
  // timer and no polling sit behind the number.
  pi.on("message_end", async (event) => {
    sampleRate(event?.message);
    tui?.requestRender();
  });

  pi.on("session_shutdown", async () => {
    clearGitTimer();
    run.running = false;
    run.tools.clear();
    run.waiting = false;
    running.clear();
    clearSubs();
    rates.length = 0;
  });
}
