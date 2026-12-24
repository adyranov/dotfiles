// Shared DCG guard core for the claude and pi hooks; approvals are printed for the operator's terminal only.
import { spawnSync } from "node:child_process";
import { lstatSync, readlinkSync, realpathSync } from "node:fs";
import { dirname, normalize } from "node:path";

const DCG_CANDIDATES = [
  `${process.env.HOME || ""}/.local/share/mise/installs/github-dicklesworthstone-destructive-command-guard/latest/dcg`,
  `${process.env.HOME || ""}/.local/share/mise/shims/dcg`,
  "/usr/local/bin/dcg",
  "dcg",
];
const DCG_TIMEOUT_MS = 10000;

// Custom-pack ids have no `dcg allow` route, so they take the allowlist; the shape test keeps interpolation safe.
function dcgApprovalCommand(rule, command) {
  if (typeof rule !== "string" || !/^[A-Za-z0-9._:-]+$/.test(rule)) return null;
  if (rule.startsWith("user."))
    return `dcg allowlist add-command '${String(command).split("'").join("'\\''")}'`;
  return `dcg allow ${rule} --reason "dcg-guard block ${rule} ${new Date().toISOString()}"`;
}

// Fail closed: no startable dcg, or no parsable verdict, blocks the command.
export function dcgBlockReason(command, cwd) {
  if (typeof command !== "string" || command.length === 0) return null;
  const payload = `${JSON.stringify({ tool_name: "Bash", tool_input: { command } })}\n`;
  const cleanEnv = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (!k.startsWith("DCG_")) cleanEnv[k] = v;
  }
  cleanEnv.DCG_FAIL_CLOSED = "1";
  let result = null;
  for (const candidate of DCG_CANDIDATES) {
    let probe;
    try {
      probe = spawnSync(candidate, ["hook", "--robot", "--batch"], {
        input: payload,
        encoding: "utf8",
        timeout: DCG_TIMEOUT_MS,
        cwd: typeof cwd === "string" && cwd ? cwd : undefined,
        env: cleanEnv,
      });
    } catch {
      continue;
    }
    if (probe.error && probe.status == null && !probe.signal) continue; // never started
    result = probe;
    break;
  }
  if (!result)
    return "Blocked by DCG: no candidate dcg binary could be started (fail-closed). Operator terminal: install/repair dcg, e.g. mise install github:Dicklesworthstone/destructive_command_guard";
  const line = String(result.stdout || "").trim().split("\n")[0];
  let verdict = null;
  try {
    verdict = line ? JSON.parse(line) : null;
  } catch {
    verdict = null;
  }
  const decision = verdict && verdict.decision;
  if (decision === "deny" || decision === "ask" || decision === "indeterminate") {
    const rule = verdict && verdict.rule_id;
    const approval = dcgApprovalCommand(rule, command);
    if (!approval)
      return `${(verdict && verdict.reason) || "Blocked by DCG (no rule id)"}\n\nRule: (none reported)\nApproval: not rule-approvable; operator terminal: dcg explain '<command>'`;
    return `${(verdict && verdict.reason) || `Blocked by DCG (${rule})`}\n\nRule: ${rule}\nApproval (operator terminal, not the agent): ${approval}; see: dcg explain`;
  }
  if (decision === "allow") return null;
  if (result.status === 0) return "Blocked by DCG: dcg exited 0 without a verdict (fail-closed).";
  return `Blocked by DCG: dcg ended without a verdict (exit ${result.status}${result.signal ? ` signal ${result.signal}` : ""}; fail-closed).`;
}

// Only the operator's own ~/.pi is a control tree; a repo-local .pi/ is ordinary project content.
const HOME_PI_PATTERNS = process.env.HOME
  ? [new RegExp(`^${process.env.HOME.replace(/\/+$/, "").replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}/\\.pi(/|$)`, "i")]
  : [];

// Tool-axis write floors (Bash writes never reach here): lexical and symlink-resolved shapes, case-folded for APFS.
const WRITE_AXIS_FLOORS = [
  {
    rule: "chezmoi.custom:git-axis-write",
    verdict: "is git hook-persistence — writing git's config (config or config.worktree) can point core.hooksPath/include.path at code git runs, a hooks-dir write IS that code",
    patterns: [
      /(^|\/)\.git$/i,
      /(^|\/)\.git(?:\/(?:modules|worktrees)\/.+)?\/(?:config|config\.worktree)$/i,
      /(^|\/)\.git(?:\/(?:modules|worktrees)\/.+)?\/hooks(\/|$)/i,
    ],
  },
  {
    rule: "chezmoi.custom:claude-instructions-write",
    verdict: "is a Claude instruction file — a write here is prompt injection the model re-reads later (CLAUDE.md, rules, agents, commands, skills)",
    patterns: [
      /(^|\/)(?:\.config\/claude|\.claude)\/CLAUDE\.md$/i,
      /(^|\/)(?:\.config\/claude|\.claude)\/(?:rules|agents|commands|skills)(\/|$)/i,
    ],
  },
  {
    rule: "chezmoi.custom:agent-safety-controls-write",
    verdict: "is an agent safety-control or MCP execution file (DCG hook, sandbox profile, managed settings, agy's hooks wiring, instruction file or agent files, or project .mcp.json) — modifying it weakens guardrails or injects commands",
    patterns: [
      /(^|\/)\.config\/(?:dcg|nono|agents)(\/|$)/i,
      /(^|\/)\.config\/codex\/(?:AGENTS\.md|config\.toml)$/i,
      /(^|\/)(?:\.gemini|\.config\/gemini)\/config\/hooks\.json$/i,
      /(^|\/)(?:\.gemini|\.config\/gemini)\/config\/mcp_config\.json$/i,
      /(^|\/)(?:\.gemini|\.config\/gemini)\/AGENTS\.md$/i,
      /(^|\/)(?:\.gemini|\.config\/gemini)\/config\/agents(\/|$)/i,
      /(^|\/)\.mcp\.json$/i,
      /(^|\/)\.claude\.json$/i,
      ...HOME_PI_PATTERNS,
      /(^|\/)(?:\.config\/claude|\.claude)\/(?:(?:hooks|agents)(\/|$)|settings(?:\.local)?\.json$)/i,
      /(^|\/)\.config\/pi\/agent\/(?:(?:extensions|agents)(\/|$)|settings\.json$|config\.yml$|mcp\.json$|SYSTEM\.md$|APPEND_SYSTEM\.md$|models\.json$|models\.yml$|auth\.json$)/i,
    ],
  },
];
const WRITE_AXIS_APPROVAL = "Approval (operator terminal, not the agent): not dcg-rule-approvable (path axis, chezmoi-managed); operator edits the write-axis floors in home/private_dot_config/exact_dcg/guard-core.mjs and chezmoi applies; see: dcg explain";

const MAX_SYMLINK_HOPS = 32;

// Resolve like the kernel: follow symlinks before `..` instead of collapsing lexically first.
function resolveOsPath(rawAbs) {
  const queue = rawAbs.split("/").filter(Boolean);
  let cur = "/";
  let hops = 0;
  while (queue.length > 0) {
    const seg = queue.shift();
    if (seg === ".") continue;
    if (seg === "..") {
      cur = dirname(cur);
      continue;
    }
    const next = cur === "/" ? `/${seg}` : `${cur}/${seg}`;
    let st = null;
    try {
      st = lstatSync(next);
    } catch {
      // Nonexistent segment: the rest is a literal tail, but `..` still climbs over it.
      cur = next;
      continue;
    }
    if (st.isSymbolicLink()) {
      hops += 1;
      if (hops > MAX_SYMLINK_HOPS) return { error: `symlink loop or >${MAX_SYMLINK_HOPS} hops while resolving ${rawAbs}` };
      const target = readlinkSync(next);
      const expanded = target.startsWith("/") ? target : `${cur === "/" ? "" : cur}/${target}`;
      if (target.startsWith("/")) cur = "/";
      const targetSegs = (target.startsWith("/") ? target : expanded.slice(cur === "/" ? 1 : cur.length + 1)).split("/").filter(Boolean);
      queue.unshift(...targetSegs);
      continue;
    }
    try {
      cur = realpathSync(next);
    } catch {
      cur = next;
    }
  }
  return { path: cur };
}

function expandHome(p) {
  if ((p === "~" || p.startsWith("~/")) && process.env.HOME) {
    return `${process.env.HOME.replace(/\/$/, "")}${p.slice(1)}`;
  }
  return p;
}

// Lexical path plus kernel-resolved path; `{ error }` on symlink-hop overflow.
function writeAxisShapes(p, cwd) {
  const expanded = expandHome(p);
  const rawAbs = expanded.startsWith("/") ? expanded : `${cwd || ""}/${expanded}`;
  const lexical = normalize(rawAbs);
  const resolved = resolveOsPath(rawAbs);
  if (resolved.error) return { error: resolved.error };
  const shapes = resolved.path === lexical ? [lexical] : [lexical, resolved.path];
  return { shapes };
}

// Fail closed: an unusable path, or a relative path with no absolute cwd to anchor it.
export function fileWriteBlockReason(filePath, cwd) {
  if (typeof filePath !== "string" || filePath.length === 0)
    return `Blocked by DCG: file-write tool call carries no usable path (type ${typeof filePath}); the write-axis floors cannot check it (fail-closed).\n\nRule: chezmoi.custom:write-axis\n${WRITE_AXIS_APPROVAL}`;
  const expanded = expandHome(filePath);
  if (!expanded.startsWith("/") && !(typeof cwd === "string" && cwd.startsWith("/")))
    return `Blocked by DCG: relative write path with no absolute cwd to anchor it (cwd type ${typeof cwd}); the write-axis floors cannot check it (fail-closed).\n\nRule: chezmoi.custom:write-axis\n${WRITE_AXIS_APPROVAL}`;
  const { shapes, error } = writeAxisShapes(expanded, cwd);
  if (error)
    return `Blocked by DCG: ${error} (fail-closed).\n\nRule: chezmoi.custom:write-axis\n${WRITE_AXIS_APPROVAL}`;
  for (const floor of WRITE_AXIS_FLOORS) {
    const shape = shapes.find((s) => floor.patterns.some((re) => re.test(s)));
    if (shape)
      return `Blocked by DCG: ${shape} ${floor.verdict}.\n\nRule: ${floor.rule}\n${WRITE_AXIS_APPROVAL}`;
  }
  return null;
}

// Validate a boundary path list; fail closed when it is empty.
export function fileWritesBlockReason(paths, cwd, label = "file-write") {
  if (!Array.isArray(paths) || paths.length === 0)
    return `Blocked by DCG: ${label} tool call yielded no target paths to validate (fail-closed).\n\nRule: chezmoi.custom:write-axis\n${WRITE_AXIS_APPROVAL}`;
  for (const p of paths) {
    const reason = fileWriteBlockReason(p, cwd);
    if (reason) return reason;
  }
  return null;
}
