// Longitudinal token/cost usage for pi: /usage reads the session JSONL files on
// demand, so the footer can stay live-only. Computed on invocation only — no
// polling, no background work, no TUI, no dependency beyond node. The report is
// one plain-text notify, which pi appends to the chat as a dim block.
import { createReadStream, readdirSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { createInterface } from "node:readline";

const DAY_MS = 86_400_000;
// Ascending, because the windows nest: index 1 is the model table's 30 days and
// the last entry is the scan cutoff, so no file older than it is ever opened.
const WINDOWS = [7, 30, 90];
const MODEL_WINDOW = 1;
const TOP_MODELS = 8;
const RECENT_SESSIONS = 10;
const MODEL_MAX = 28;
const MIN_WIDTH = 60;
const MAX_WIDTH = 100;
const FALLBACK_WIDTH = 80;
// Columns the model id gets once every fixed column fits: the fixed columns plus
// their two-space gutters leave this much of an 80-column row for it.
const MODEL_BUDGET = 46;
// A session id is a ULID, so its first 10 characters are the creation timestamp:
// 8 of them would print one row per colliding id for sessions opened in the same
// second. 13 characters reach into the random group, which is what distinguishes
// those files (measured on the operator's 34 real session files).
const SHORT_ID = 13;
// Tools whose result carries a child's usage rolled up into the parent's ledger.
// pi-subagents writes the child's spend on the subagent result and again on the
// background wait that returns it, while the child's own session files are read
// below, so every name here would otherwise bill the same tokens a second time.
const ROLLUP_TOOLS = new Set(["subagent", "bg_wait"]);

function num(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : 0;
}

function cut(text, max) {
  return text.length <= max ? text : `${text.slice(0, Math.max(0, max - 1))}…`;
}

// Same tiers as pi's own footer and lean-footer, so a number means one thing.
function formatTokens(value) {
  if (!(value >= 0)) return "0";
  if (value < 1000) return `${value}`;
  if (value < 10_000) return `${(value / 1000).toFixed(1)}k`;
  if (value < 1_000_000) return `${Math.round(value / 1000)}k`;
  if (value < 10_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  return `${Math.round(value / 1_000_000)}M`;
}

const formatCost = (value) => `$${(value ?? 0).toFixed(2)}`;
const formatDay = (at) => new Date(at).toISOString().slice(0, 10);

// pi states totalTokens on every turn; the sum is only for lines that predate it.
function turnTotal(usage) {
  const stated = num(usage.totalTokens);
  return stated > 0 ? stated : num(usage.input) + num(usage.cacheRead) + num(usage.cacheWrite) + num(usage.output) + num(usage.reasoning);
}

function bucket() {
  return { turns: 0, sessions: 0, input: 0, cacheRead: 0, output: 0, total: 0, cost: 0 };
}

function addUsage(row, usage) {
  row.turns += 1;
  row.input += num(usage.input);
  row.cacheRead += num(usage.cacheRead);
  row.output += num(usage.output);
  row.total += turnTotal(usage);
  row.cost += num(usage.cost?.total);
}

function mergeRows(target, source) {
  for (const key of ["turns", "input", "cacheRead", "output", "total", "cost"]) target[key] += source[key];
}

// The entry types pi counts toward session totals, the same rule lean-footer and
// pi's own footer apply: usage that arrives outside an assistant message — a cache
// warm, a compaction summary, a branch summary — is real spend.
const USAGE_ENTRIES = new Set(["usage", "branch_summary", "compaction"]);
const USAGE_MESSAGES = new Set(["assistant", "toolResult"]);

function entryUsage(entry) {
  if (USAGE_ENTRIES.has(entry?.type)) return entry.usage;
  if (entry?.type === "message" && USAGE_MESSAGES.has(entry.message?.role)) return entry.message.usage;
  return null;
}

// One line to a turn, or null for everything that carries no usage: the non-message
// entry types (session, session_info, model_change, thinking_level_change), the
// roles pi leaves usage null on, aborted turns, and malformed lines. The mtime is
// the last-resort date so an undated turn still lands in a window.
function parseTurn(line, fallbackAt) {
  let entry;
  try {
    entry = JSON.parse(line);
  } catch {
    return null;
  }
  // A subagent's spend is rolled up into the parent's own row, and the children
  // are read from their own files below: counting both would bill them twice.
  if (entry?.message?.role === "toolResult" && ROLLUP_TOOLS.has(entry?.message?.toolName)) return null;
  const usage = entryUsage(entry);
  if (!usage || typeof usage !== "object") return null;
  const at = Date.parse(entry?.timestamp ?? "") || num(entry?.message?.timestamp) || fallbackAt;
  return { at, model: entry?.model || entry?.message?.model || "unknown", usage };
}

// Session dir as pi resolved it: settings `sessionDir`, PI_CODING_AGENT_SESSION_DIR
// and --session-dir all land in getSessionDir(). The fallback only matters when no
// session manager is reachable.
function sessionDirOf(ctx) {
  try {
    const dir = ctx?.sessionManager?.getSessionDir?.();
    if (typeof dir === "string" && dir !== "") return dir;
  } catch {
    /* no session manager: fall through */
  }
  const env = process.env.PI_CODING_AGENT_SESSION_DIR;
  return env || join(homedir(), ".local", "state", "pi", "sessions");
}

// ExtensionUIContext exposes no terminal width — only setFooter's render(width)
// and ui.custom()'s TUI carry one, and neither is reachable from a command
// handler — so read the tty and cap the table instead of letting it wrap.
function termWidth() {
  const columns = process.stdout?.columns;
  return Math.min(MAX_WIDTH, Math.max(MIN_WIDTH, num(columns) > 0 ? columns : FALLBACK_WIDTH));
}

async function scanFile(path, starts, mtime) {
  // `at` is the newest turn date, not the mtime: a session resumed after a pause
  // belongs under its last turn. The mtime only stands in when no turn is dated.
  const file = { buckets: WINDOWS.map(bucket), models: new Map(), turns: 0, total: 0, cost: 0, at: 0 };
  let lines;
  try {
    lines = createInterface({ input: createReadStream(path), crlfDelay: Infinity });
  } catch {
    return file;
  }
  try {
    for await (const line of lines) {
      const turn = parseTurn(line, mtime);
      if (!turn) continue;
      file.turns += 1;
      file.total += turnTotal(turn.usage);
      file.cost += num(turn.usage.cost?.total);
      if (turn.at > file.at) file.at = turn.at;
      WINDOWS.forEach((_, index) => {
        if (turn.at >= starts[index]) addUsage(file.buckets[index], turn.usage);
      });
      if (turn.at >= starts[MODEL_WINDOW]) {
        file.models.set(turn.model, (file.models.get(turn.model) ?? 0) + turnTotal(turn.usage));
      }
    }
  } catch {
    // Unreadable halfway through: report what was read rather than nothing.
  } finally {
    try {
      lines.close();
    } catch {
      /* already closed */
    }
  }
  return file;
}

// pi-subagents writes each child's own transcript beside the parent it was started
// from, at <sessionDir>/<parent-basename>/<runId>/run-N/session.jsonl
// (pi-subagents extension/index.js:120-131). Only a fraction of what a child spent
// reaches the parent's file, so the tree is walked and every transcript below it is
// folded into the parent's row rather than reported as a session of its own.
function childSessions(dir, parentName) {
  const found = [];
  const stack = [join(dir, basename(parentName, ".jsonl"))];
  // shortcut: 512 directories is far past one run's children; a fan-out larger than
  // that would under-report, and the fix is a real walk with a counter.
  for (let seen = 0; stack.length > 0 && seen < 512; seen += 1) {
    const here = stack.pop();
    let entries;
    try {
      entries = readdirSync(here, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const entry of entries) {
      const path = join(here, entry.name);
      if (entry.isDirectory()) stack.push(path);
      else if (entry.name === "session.jsonl") found.push(path);
    }
  }
  return found;
}

async function collect(dir) {
  const now = Date.now();
  const starts = WINDOWS.map((days) => now - days * DAY_MS);
  const totals = WINDOWS.map(bucket);
  const models = new Map();
  const sessions = [];
  let names;
  try {
    names = readdirSync(dir);
  } catch {
    return { totals, models, sessions };
  }
  for (const name of names.sort()) {
    if (!name.endsWith(".jsonl")) continue;
    const path = join(dir, name);
    let mtime;
    try {
      mtime = statSync(path).mtimeMs;
    } catch {
      continue;
    }
    if (mtime < starts[WINDOWS.length - 1]) continue;
    const file = await scanFile(path, starts, mtime);
    for (const child of childSessions(dir, name)) {
      let childMtime;
      try {
        childMtime = statSync(child).mtimeMs;
      } catch {
        continue;
      }
      mergeFile(file, await scanFile(child, starts, childMtime));
    }
    if (file.turns === 0) continue;
    file.buckets.forEach((row, index) => {
      if (row.turns === 0) return;
      totals[index].sessions += 1;
      mergeRows(totals[index], row);
    });
    for (const [model, tokens] of file.models) models.set(model, (models.get(model) ?? 0) + tokens);
    // pi names the file <start-timestamp>_<session-id>.jsonl.
    sessions.push({ at: file.at || mtime, id: basename(name, ".jsonl").split("_").pop().slice(0, SHORT_ID), model: topModel(file.models), turns: file.turns, total: file.total, cost: file.cost });
  }
  sessions.sort((a, b) => b.at - a.at);
  return { totals, models, sessions };
}

const topModel = (models) => [...models.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] ?? "unknown";

// A child's turns belong to the parent's row, its own file included: both are the
// same piece of work, and the parent is the session the operator started.
function mergeFile(target, source) {
  target.buckets.forEach((row, index) => mergeRows(row, source.buckets[index]));
  for (const [model, tokens] of source.models) target.models.set(model, (target.models.get(model) ?? 0) + tokens);
  target.turns += source.turns;
  target.total += source.total;
  target.cost += source.cost;
  if (source.at > target.at) target.at = source.at;
}

// Cells are pre-cut to the width, so the table only has to align columns.
function table(rows, align) {
  // A window that is empty while an older one is not has no row to measure, and
  // reading rows[0] on it would throw the whole report away.
  if (rows.length === 0) return [];
  const widths = rows[0].map((_, column) => Math.max(...rows.map((row) => row[column].length)));
  return rows.map((row) =>
    row
      .map((cell, column) => (align[column] === "l" ? cell.padEnd(widths[column]) : cell.padStart(widths[column])))
      .join("  ")
      .trimEnd(),
  );
}

async function report(ctx) {
  const dir = sessionDirOf(ctx);
  const width = termWidth();
  const modelMax = Math.max(12, Math.min(MODEL_MAX, width - MODEL_BUDGET));
  const { totals, models, sessions } = await collect(dir);
  if (totals.every((row) => row.turns === 0)) return [`no usage data (${dir})`];

  const lines = [`token + cost usage — ${cut(dir, Math.max(20, width - 20))}`];
  lines.push(
    ...table(
      [
        ["window", "turns", "sessions", "input", "cacheRead", "output", "total", "cost"],
        ...WINDOWS.map((days, index) => {
          const row = totals[index];
          return [
            `${days}d`,
            String(row.turns),
            String(row.sessions),
            formatTokens(row.input),
            formatTokens(row.cacheRead),
            formatTokens(row.output),
            formatTokens(row.total),
            formatCost(row.cost),
          ];
        }),
      ],
      ["l", "r", "r", "r", "r", "r", "r", "r"],
    ),
  );

  const ranked = [...models.entries()].sort((a, b) => b[1] - a[1]).slice(0, TOP_MODELS);
  lines.push("", `top models (${WINDOWS[MODEL_WINDOW]}d by tokens)`);
  lines.push(...(ranked.length ? table(ranked.map(([model, tokens]) => [cut(model, modelMax), formatTokens(tokens)]), ["l", "r"]) : ["(none)"]));

  lines.push("", `last sessions (${RECENT_SESSIONS} newest)`);
  lines.push(
    ...table(
      sessions.slice(0, RECENT_SESSIONS).map((s) => [formatDay(s.at), s.id, cut(s.model, modelMax), String(s.turns), formatTokens(s.total), formatCost(s.cost)]),
      ["l", "l", "l", "r", "r", "r"],
    ),
  );
  return lines.map((line) => line.slice(0, width));
}

export default function leanUsage(pi) {
  pi.registerCommand("usage", {
    description: "Token and cost usage over the last 7, 30 and 90 days",
    handler: async (_args, ctx) => {
      try {
        ctx.ui.notify((await report(ctx)).join("\n"), "info");
      } catch (error) {
        ctx.ui.notify(`usage: ${error?.message ?? error}`, "error");
      }
    },
  });
}
