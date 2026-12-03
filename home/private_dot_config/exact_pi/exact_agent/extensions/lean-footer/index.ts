// Lean footer: the active preset, the model it chose, what the session has cost and
// where it is. /preset and the subagent route stamping live in lean-preset.
//
// Glyph policy: mark the exception, not the norm. Stable facts read as words; each
// glyph is one terminal cell wide and carries a value.
import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
// pi aliases this specifier for every extension, so it resolves in both runtimes.
// Terminals measure a row in cells, and pi's own footer measures the same way.
import { visibleWidth } from "@earendil-works/pi-tui";

// The entry type /preset persists its choice under; the newest one is the preset on.
const PRESET_ENTRY = "lean-preset";
const SEP = " · ";
// Smallest gap the two groups on a row may share; below it they read as one run.
const MIN_GAP = 2;
const PATH_MAX = 40;
const FALLBACK_SUBAGENT_LIMIT = 3;
// Git is the only command here. Coalesce bursts of events into one call, and never
// poll: outside agent events, wait half a minute between them.
const GIT_DEBOUNCE_MS = 250;
const GIT_MIN_GAP_MS = 30_000;
const GIT_TIMEOUT_MS = 2000;
const CONTEXT_WARNING = 70;
const CONTEXT_ERROR = 85;
// Cache hit rate steps once out of structure and once more to warning, and up to a
// coloured ↻ once the cache is doing the work.
const CACHE_TEXT = 50;
const CACHE_WARNING = 20;
const CACHE_HIGHLIGHT = 80;
// Entry types whose `usage` pi counts toward session totals, matching pi's own footer.
const USAGE_ENTRIES = new Set(["usage", "branch_summary", "compaction"]);
const USAGE_MESSAGES = new Set(["assistant", "toolResult"]);

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

// The subagent config sits at pi's agent root while this file's own depth depends on
// how pi discovered it, so walk the plausible depths.
function subagentLimit(extDir) {
  for (let up = 0; up < 3; up += 1) {
    const dir = join(extDir, ...Array(up).fill(".."));
    if (readJson(join(dir, "presets.json"))) {
      const limit = Number(readJson(join(dir, "extensions", "subagent", "config.json"))?.maxActiveAsyncRunsPerSession);
      return Number.isInteger(limit) && limit > 0 ? limit : FALLBACK_SUBAGENT_LIMIT;
    }
  }
  return FALLBACK_SUBAGENT_LIMIT;
}

// Same steps as pi's built-in footer, so a number means the same thing here.
function formatTokens(value) {
  if (!(value >= 0)) return "0";
  if (value < 1000) return `${value}`;
  if (value < 10_000) return `${(value / 1000).toFixed(1)}k`;
  if (value < 1_000_000) return `${Math.round(value / 1000)}k`;
  if (value < 10_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  return `${Math.round(value / 1_000_000)}M`;
}

// Tail-elide at component boundaries: the trailing components are the ones that
// identify the cwd, and a cut mid-directory reads as noise.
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
// plus one line per uncommitted path. The branch name stays pi's own.
function parseGitStatus(out) {
  const lines = (out ?? "").split("\n");
  const head = lines[0] ?? "";
  if (!head.startsWith("## ")) return null;
  const ahead = Number(/\bahead (\d+)/.exec(head)?.[1] ?? 0);
  const behind = Number(/\bbehind (\d+)/.exec(head)?.[1] ?? 0);
  const paths = lines.slice(1).filter((line) => line.trim() !== "");
  // Untracked is a different question from a tracked path that changed.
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

function cacheRole(rate) {
  if (rate == null) return "structure";
  if (rate >= CACHE_HIGHLIGHT) return "good";
  if (rate >= CACHE_TEXT) return "structure";
  if (rate >= CACHE_WARNING) return "text";
  return "caution";
}

// One table: what a field means → the pi theme token that paints it. A name a theme
// does not define makes theme.fg() throw, so only pi's own tokens appear here.
const ROLE = {
  structure: "dim",
  text: "text",
  quiet: "muted",
  good: "success",
  caution: "warning",
  stop: "error",
  route: "mdCode",
  path: "mdLink",
};

const paint = (theme, role, text) => theme.fg(ROLE[role] ?? ROLE.text, text);

// A segment is { prio, role, text }: prio 1 is the fact you least want to lose, and
// a segment is whole, so nothing is ever cut mid-word.
const segWidth = (seg) => visibleWidth(seg.text);

function rowWidth(segs) {
  return segs.reduce((sum, seg) => sum + segWidth(seg), 0) + Math.max(0, segs.length - 1) * SEP.length;
}

function fitRow(segs, width) {
  const kept = segs.filter((seg) => segWidth(seg) > 0);
  // Drop one priority step at a time, least important first; the loop ends when the
  // row fits or nothing is left, so it can never run past width.
  for (let worst = Math.max(0, ...kept.map((seg) => seg.prio)); kept.length > 0 && rowWidth(kept) > width; worst -= 1) {
    for (const loser of kept.filter((seg) => seg.prio === worst)) kept.splice(kept.indexOf(loser), 1);
  }
  return kept;
}

const drawRow = (segs, theme) => segs.map((seg) => paint(theme, seg.role, seg.text)).join(paint(theme, "structure", SEP));

// One line, two groups: the left group at column 0 and the right group ending on the
// last column. The right group loses its cheapest facts first; once it is empty the
// row falls back to a single fitted group rather than to a left-only row.
function drawGroups({ left, right }, theme, width) {
  const head = left.filter((seg) => segWidth(seg) > 0);
  const tail = fitRow(right, width - rowWidth(head) - MIN_GAP);
  if (tail.length === 0) return drawRow(fitRow([...left, ...right], width), theme);
  // A glyph added after the fit check (narrow panes, wide glyphs) can push this
  // negative, and a negative repeat throws; clamp instead of guessing which side is wrong.
  const pad = " ".repeat(Math.max(0, width - rowWidth(head) - rowWidth(tail)));
  return `${drawRow(head, theme)}${pad}${drawRow(tail, theme)}`;
}

export default function leanFooter(pi) {
  const limit = subagentLimit(dirname(fileURLToPath(import.meta.url)));
  let ctx = null;
  let tui = null;
  let provider = null;
  let preset = null;
  let totals = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
  let git = null;
  let gitTimer = null;
  let gitAt = 0;
  // Children of this session, counted from pi-subagents' lifecycle events on pi's bus.
  const running = new Set();

  const thinkingLevel = () => ctx?.thinkingLevel ?? pi.getThinkingLevel?.() ?? "off";

  // The display takes /preset's persisted choice as it stands: recovering a preset
  // from the model route is the preset extension's job, not this row's.
  function readPreset() {
    preset = null;
    try {
      for (const entry of ctx?.sessionManager?.getEntries?.() ?? []) {
        if (entry?.type === "custom" && entry.customType === PRESET_ENTRY && typeof entry?.data?.name === "string") preset = entry.data.name;
      }
    } catch {
      /* ledger unreadable: the field reads "no preset" */
    }
  }

  function readTotals() {
    totals = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0 };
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
  }

  // pi reports the branch, not the worktree state, so this is the only command the
  // footer runs. Failures leave `git` null: the row then shows the branch alone.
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

  // The launcher exports AGENT_SANDBOX=1 when it put pi inside a nono profile, so an
  // unmarked session is a process holding real credential values: that is the one
  // fact worth a warning glyph, and absence is the normal state.
  function sandboxSeg() {
    const marker = process.env.AGENT_SANDBOX;
    return marker === undefined || marker === "" ? [{ prio: 2, role: "caution", text: "⚠" }] : [];
  }

  function contextSeg() {
    let usage = null;
    try {
      usage = ctx?.getContextUsage?.() ?? null;
    } catch {
      /* no session yet */
    }
    const window = usage?.contextWindow ?? ctx?.model?.contextWindow ?? 0;
    if (!window) return [];
    const percent = usage?.percent ?? null;
    const value = `${usage?.tokens == null ? "?" : formatTokens(usage.tokens)}/${formatTokens(window)}`;
    const role = bandRole(percent);
    const text = percent == null ? `ctx ${value}` : `ctx ${value} (${Math.round(percent)}%)`;
    return [{ prio: 1, role, text }];
  }

  // The cache pair is vanity; what a session needs is whether the prompt cache is
  // being served, over the whole ledger.
  function cacheSeg() {
    const read = totals.input + totals.cacheRead + totals.cacheWrite;
    const rate = read > 0 ? (totals.cacheRead / read) * 100 : null;
    const role = cacheRole(rate);
    const value = rate == null ? "?%" : `${Math.round(rate)}%`;
    // ↻ is the mark of the one cache state worth a glyph.
    return [{ prio: 4, role, text: `cache ${role === "good" ? `↻ ${value}` : value}` }];
  }

  function costSeg() {
    // Cumulative for the whole session ledger, and never hidden, because a field that
    // disappears makes the row jump: a served session simply reads as a dimmed $0.00.
    return [{ prio: 3, role: totals.cost > 0 ? "quiet" : "structure", text: `$${totals.cost.toFixed(2)}` }];
  }

  function worktreeSegs() {
    const branch = provider?.getGitBranch?.() ?? null;
    if (!branch) return [];
    const segs = [{ prio: 2, role: "good", text: `⎇ ${branch}` }];
    if (git?.dirty) segs.push({ prio: 2, role: "caution", text: `✎${git.dirty}` });
    if (git?.untracked) segs.push({ prio: 2, role: "caution", text: `✚${git.untracked}` });
    if (git?.ahead) segs.push({ prio: 4, role: "delta", text: `⇡${git.ahead}` });
    if (git?.behind) segs.push({ prio: 4, role: "delta", text: `⇣${git.behind}` });
    return segs;
  }

  function topRow() {
    return {
      left: [
        { prio: 3, role: "route", text: preset ?? "no preset" },
        { prio: 2, role: "route", text: ctx?.model?.id ?? "no model" },
        { prio: 5, role: "text", text: thinkingLevel() },
      ],
      right: [
        ...contextSeg(),
        { prio: 6, role: "structure", text: `sub ${running.size}${limit ? `/${limit}` : ""}` },
      ],
    };
  }

  function bottomRow() {
    return {
      left: [{ prio: 1, role: "path", text: shortenPath(ctx?.sessionManager?.getCwd?.() ?? "") }, ...worktreeSegs()],
      right: [...cacheSeg(), ...costSeg(), ...sandboxSeg()],
    };
  }

  pi.events.on("subagent:async-started", (payload) => {
    // pi-subagents tags runs with `sessionManager.getSessionFile() ?? getSessionId()`,
    // so compare the same pair or every started event looks foreign.
    const id = payload?.id;
    const session = ctx?.sessionManager?.getSessionFile?.() ?? ctx?.sessionManager?.getSessionId?.();
    if (typeof id !== "string" || id.length === 0) return;
    if (payload.sessionId && session && payload.sessionId !== session) return;
    running.add(id);
    tui?.requestRender();
  });
  for (const event of ["subagent:async-complete", "subagent:process-terminal"]) {
    pi.events.on(event, (payload) => {
      // The process-terminal proof carries `runId`, not `id`.
      running.delete(payload?.id ?? payload?.runId);
      tui?.requestRender();
    });
  }

  // /preset appends its entry after it sets the model, so the model event alone can
  // arrive before the choice is persisted: re-read both here as well.
  const refresh = () => {
    readTotals();
    readPreset();
    tui?.requestRender();
  };

  pi.on("session_start", async (_event, startCtx) => {
    ctx = startCtx;
    running.clear();
    git = null;
    clearGitTimer();
    readTotals();
    readPreset();
    if (!startCtx.hasUI) return;
    startCtx.ui.setFooter((instance, theme, footerData) => {
      tui = instance;
      provider = footerData;
      refreshGit(true);
      const unsubscribe = footerData.onBranchChange(() => {
        // A branch flip from another shell is not an agent event, so it obeys the
        // interval floor.
        refreshGit(false);
        instance.requestRender();
      });
      return {
        dispose: () => {
          unsubscribe();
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
          // shortcut: below about 18 columns nothing is legible; upgrade only if pi
          // ever renders that narrow.
          lines.push(top !== "" ? top : theme.fg("dim", "…"));
          const bottom = bottomRow();
          const required = [...bottom.left, ...bottom.right].filter((seg) => seg.prio <= 2);
          if (rowWidth(required) <= width) {
            const line = drawGroups(bottom, theme, width);
            if (line !== "") lines.push(line);
          }
          return lines;
        },
      };
    });
  });

  // A /preset switch sets the model and the thinking level, so these two events are
  // also where the persisted preset name arrives.
  for (const event of ["model_select", "thinking_level_select"]) {
    pi.on(event, async (_event, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      readPreset();
      tui?.requestRender();
    });
  }

  // Usage appends as a run closes, and a commit tends to land with it.
  for (const event of ["agent_end", "agent_settled", "turn_end"]) {
    pi.on(event, async (_event, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      refresh();
      refreshGit(true);
    });
  }

  pi.on("session_shutdown", async () => {
    clearGitTimer();
    running.clear();
  });
}
