// Lean footer: the active preset, the model it chose, what the session has cost and
// where it is. /preset and the subagent route stamping live in lean-preset.
//
// Glyph policy: mark the exception, not the norm. Stable facts read as words; each
// glyph is one terminal cell wide and carries a value.
import { homedir } from "node:os";
// pi aliases this specifier for every extension, so it resolves in both runtimes.
// Terminals measure a row in cells, and pi's own footer measures the same way.
import { visibleWidth } from "@earendil-works/pi-tui";

// The entry type /preset persists its choice under; the newest one is the preset on.
const PRESET_ENTRY = "lean-preset";
const SEP = " · ";
// Smallest gap the two groups on a row may share; below it they read as one run.
const MIN_GAP = 2;
const PATH_MAX = 40;
// Entry types whose `usage` pi counts toward session totals, matching pi's own footer.
const USAGE_ENTRIES = new Set(["usage", "branch_summary", "compaction"]);
const USAGE_MESSAGES = new Set(["assistant", "toolResult"]);

// A context window reads in thousands; below that the raw count is the clearer fact.
const formatTokens = (value) => (!(value >= 0) ? "0" : value < 1000 ? `${value}` : `${Math.round(value / 1000)}k`);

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

function entryUsage(entry) {
  if (USAGE_ENTRIES.has(entry?.type)) return entry.usage;
  if (entry?.type === "message" && USAGE_MESSAGES.has(entry.message?.role)) return entry.message.usage;
  return null;
}

// A segment is { prio, text }: prio 1 is the fact you least want to lose, and a
// segment is whole, so nothing is ever cut mid-word.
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

const drawRow = (segs) => segs.map((seg) => seg.text).join(SEP);

// One line, two groups: the left group at column 0 and the right group ending on the
// last column. The right group loses its cheapest facts first; once it is empty the
// row falls back to a single fitted group rather than to a left-only row.
function drawGroups({ left, right }, width) {
  const head = left.filter((seg) => segWidth(seg) > 0);
  const tail = fitRow(right, width - rowWidth(head) - MIN_GAP);
  if (tail.length === 0) return drawRow(fitRow([...left, ...right], width));
  // A glyph added after the fit check (narrow panes, wide glyphs) can push this
  // negative, and a negative repeat throws; clamp instead of guessing which side is wrong.
  const pad = " ".repeat(Math.max(0, width - rowWidth(head) - rowWidth(tail)));
  return `${drawRow(head)}${pad}${drawRow(tail)}`;
}

export default function leanFooter(pi) {
  let ctx = null;
  let tui = null;
  let provider = null;
  let preset = null;
  let cost = 0;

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

  // The session total, cumulative over its whole ledger. Token and cache breakdowns
  // belong to /usage, which has the lines to show them.
  function readCost() {
    cost = 0;
    try {
      for (const entry of ctx?.sessionManager?.getEntries?.() ?? []) cost += entryUsage(entry)?.cost?.total ?? 0;
    } catch {
      /* ledger unreadable */
    }
  }

  // The launcher exports AGENT_SANDBOX=1 when it put pi inside a nono profile, so an
  // unmarked session is a process holding real credential values: that is the one
  // fact worth a warning glyph, and absence is the normal state.
  function sandboxSeg() {
    const marker = process.env.AGENT_SANDBOX;
    return marker === undefined || marker === "" ? [{ prio: 2, text: "⚠" }] : [];
  }

  // The percentage is the fact; the row does not escalate past it.
  function contextSeg() {
    let usage = null;
    try {
      usage = ctx?.getContextUsage?.() ?? null;
    } catch {
      /* no session yet */
    }
    const window = usage?.contextWindow ?? ctx?.model?.contextWindow ?? 0;
    if (!window) return [];
    const value = `${usage?.tokens == null ? "?" : formatTokens(usage.tokens)}/${formatTokens(window)}`;
    const text = usage?.percent == null ? `ctx ${value}` : `ctx ${value} (${Math.round(usage.percent)}%)`;
    return [{ prio: 1, text }];
  }

  function costSeg() {
    // Never hidden, because a field that disappears makes the row jump: a served
    // session simply reads $0.00.
    return [{ prio: 3, text: `$${cost.toFixed(2)}` }];
  }

  // pi's footer data carries the branch name for free; the worktree state behind it
  // would cost a git status per event, so the row shows the branch alone.
  function branchSeg() {
    const branch = provider?.getGitBranch?.() ?? null;
    return branch ? [{ prio: 2, text: `⎇ ${branch}` }] : [];
  }

  function topRow() {
    return {
      left: [
        { prio: 3, text: preset ?? "no preset" },
        { prio: 2, text: ctx?.model?.id ?? "no model" },
        { prio: 5, text: thinkingLevel() },
      ],
      right: contextSeg(),
    };
  }

  function bottomRow() {
    return {
      left: [{ prio: 1, text: shortenPath(ctx?.sessionManager?.getCwd?.() ?? "") }, ...branchSeg()],
      right: [...costSeg(), ...sandboxSeg()],
    };
  }

  // /preset appends its entry after it sets the model, so the model event alone can
  // arrive before the choice is persisted: re-read both here as well.
  const refresh = () => {
    readCost();
    readPreset();
    tui?.requestRender();
  };

  pi.on("session_start", async (_event, startCtx) => {
    ctx = startCtx;
    readCost();
    readPreset();
    if (!startCtx.hasUI) return;
    startCtx.ui.setFooter((instance, _theme, footerData) => {
      tui = instance;
      provider = footerData;
      // A branch flip from another shell is not an agent event, so the row asks for
      // its own redraw.
      const unsubscribe = footerData.onBranchChange(() => instance.requestRender());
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
          const top = drawGroups(topRow(), width);
          // shortcut: below about 18 columns nothing is legible; upgrade only if pi
          // ever renders that narrow.
          lines.push(top !== "" ? top : "…");
          const bottom = bottomRow();
          const required = [...bottom.left, ...bottom.right].filter((seg) => seg.prio <= 2);
          if (rowWidth(required) <= width) {
            const line = drawGroups(bottom, width);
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

  // Usage appends as a run closes.
  for (const event of ["agent_end", "agent_settled", "turn_end"]) {
    pi.on(event, async (_event, eventCtx) => {
      if (eventCtx) ctx = eventCtx;
      refresh();
    });
  }
}
