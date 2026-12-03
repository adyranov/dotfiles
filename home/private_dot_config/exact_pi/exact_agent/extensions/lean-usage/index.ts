// pi /usage: per-model token and cost totals for the last 7 and 30 days, read
// from the session JSONL files on demand — no polling, no background work.
import { createReadStream, readdirSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { createInterface } from "node:readline";

const DAY_MS = 86_400_000;
const DAYS = [7, 30];
// Usage outside an assistant message — a cache warm, a compaction, a branch
// summary — is real spend.
const USAGE_ENTRIES = new Set(["usage", "branch_summary", "compaction"]);
const USAGE_MESSAGES = new Set(["assistant", "toolResult"]);
// A child's spend is rolled up onto the parent's tool result *and* counted from
// the child's own transcript below, so the rollup entries would bill it twice.
const ROLLUP_TOOLS = new Set(["subagent", "bg_wait"]);

const num = (value) => (typeof value === "number" && Number.isFinite(value) ? value : 0);
const formatCost = (value) => `$${(value ?? 0).toFixed(2)}`;

// Same steps as pi's own footer, so a number means one thing everywhere.
function formatTokens(value) {
  if (!(value >= 1000)) return `${Math.max(0, Math.round(value))}`;
  if (value < 10_000) return `${(value / 1000).toFixed(1)}k`;
  if (value < 1_000_000) return `${Math.round(value / 1000)}k`;
  if (value < 10_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  return `${Math.round(value / 1_000_000)}M`;
}

// pi states totalTokens on every turn; the sum is only for lines that predate it.
function turnTotal(usage) {
  const stated = num(usage.totalTokens);
  return stated > 0 ? stated : num(usage.input) + num(usage.cacheRead) + num(usage.cacheWrite) + num(usage.output) + num(usage.reasoning);
}

function entryUsage(entry) {
  if (USAGE_ENTRIES.has(entry?.type)) return entry.usage;
  if (entry?.type === "message" && USAGE_MESSAGES.has(entry.message?.role)) return entry.message.usage;
  return null;
}

// One turn, or null for the entries, roles and truncated lines without usage.
// The file mtime is the last-resort date so an undated turn still lands here.
function parseTurn(line, fallbackAt) {
  let entry;
  try {
    entry = JSON.parse(line);
  } catch {
    return null;
  }
  if (entry?.message?.role === "toolResult" && ROLLUP_TOOLS.has(entry?.message?.toolName)) return null;
  const usage = entryUsage(entry);
  if (!usage || typeof usage !== "object") return null;
  const at = Date.parse(entry?.timestamp ?? "") || num(entry?.message?.timestamp) || fallbackAt;
  return { at, model: entry?.model || entry?.message?.model || "unknown", usage };
}

// The session dir pi resolved: settings `sessionDir`, PI_CODING_AGENT_SESSION_DIR
// and --session-dir all land in getSessionDir().
function sessionDirOf(ctx) {
  try {
    const dir = ctx?.sessionManager?.getSessionDir?.();
    if (typeof dir === "string" && dir !== "") return dir;
  } catch {
    /* no session manager: fall through */
  }
  return process.env.PI_CODING_AGENT_SESSION_DIR || join(homedir(), ".local", "state", "pi", "sessions");
}

const mtimeOf = (path) => {
  try {
    return statSync(path).mtimeMs;
  } catch {
    return 0;
  }
};

// pi-subagents writes each child's transcript at
// <sessionDir>/<parent-basename>/<runId>/run-N/session.jsonl.
function childSessions(dir, parentName) {
  const root = join(dir, basename(parentName, ".jsonl"));
  try {
    return readdirSync(root, { recursive: true })
      .map((name) => join(root, name))
      .filter((path) => basename(path) === "session.jsonl");
  } catch {
    return [];
  }
}

async function scanFile(path, starts, totals, fallbackAt) {
  let lines;
  try {
    lines = createInterface({ input: createReadStream(path), crlfDelay: Infinity });
  } catch {
    return;
  }
  try {
    for await (const line of lines) {
      const turn = parseTurn(line, fallbackAt);
      if (!turn) continue;
      totals.forEach((models, index) => {
        if (turn.at < starts[index]) return;
        const row = models.get(turn.model) ?? { tokens: 0, cost: 0 };
        row.tokens += turnTotal(turn.usage);
        row.cost += num(turn.usage.cost?.total);
        models.set(turn.model, row);
      });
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
}

async function collect(dir) {
  const starts = DAYS.map((days) => Date.now() - days * DAY_MS);
  const totals = DAYS.map(() => new Map());
  let names;
  try {
    names = readdirSync(dir);
  } catch {
    return totals;
  }
  for (const name of names.sort()) {
    if (!name.endsWith(".jsonl")) continue;
    const path = join(dir, name);
    // The mtime only decides whether a file is worth opening; every turn dates
    // itself, so nothing older than the widest window lands in a total.
    if (mtimeOf(path) < starts[starts.length - 1]) continue;
    for (const file of [path, ...childSessions(dir, name)]) await scanFile(file, starts, totals, mtimeOf(file));
  }
  return totals;
}

async function report(ctx) {
  const dir = sessionDirOf(ctx);
  const totals = await collect(dir);
  if (totals.every((models) => models.size === 0)) return [`no usage data (${dir})`];
  const lines = [];
  DAYS.forEach((days, index) => {
    lines.push(`last ${days} days`);
    const ranked = [...totals[index].entries()].sort((a, b) => b[1].tokens - a[1].tokens);
    if (ranked.length === 0) lines.push("(none)");
    for (const [model, row] of ranked) lines.push(`${model}  ${formatTokens(row.tokens)}  ${formatCost(row.cost)}`);
  });
  return lines;
}

export default function leanUsage(pi) {
  pi.registerCommand("usage", {
    description: "Per-model token and cost totals for the last 7 and 30 days",
    handler: async (_args, ctx) => {
      try {
        ctx.ui.notify((await report(ctx)).join("\n"), "info");
      } catch (error) {
        ctx.ui.notify(`usage: ${error?.message ?? error}`, "error");
      }
    },
  });
}
