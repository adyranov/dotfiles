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
  if (rule.startsWith("user.") || rule.startsWith("chezmoi.custom:"))
    return `dcg allowlist add-command '${String(command).split("'").join("'\\''")}'`;
  return `dcg allow ${rule} --reason "dcg-guard block ${rule} ${new Date().toISOString()}"`;
}

// One dcg probe of a command: { verdict } when the first stdout line parsed as
// a verdict, { error } when no candidate could be started. The fail-closed
// wording lives in the callers.
function probeDcg(command, cwd) {
  const payload = `${JSON.stringify({ tool_name: "Bash", tool_input: { command } })}\n`;
  const cleanEnv = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (!k.startsWith("DCG_")) cleanEnv[k] = v;
  }
  cleanEnv.DCG_FAIL_CLOSED = "1";
  for (const candidate of DCG_CANDIDATES) {
    let result = null;
    try {
      result = spawnSync(candidate, ["hook", "--robot", "--batch"], {
        input: payload,
        encoding: "utf8",
        timeout: DCG_TIMEOUT_MS,
        cwd: typeof cwd === "string" && cwd ? cwd : undefined,
        env: cleanEnv,
      });
    } catch {
      continue;
    }
    if (result.error && result.status == null && !result.signal) continue; // never started
    const line = String(result.stdout || "").trim().split("\n")[0];
    let verdict = null;
    try {
      verdict = line ? JSON.parse(line) : null;
    } catch {
      verdict = null;
    }
    return { result, verdict };
  }
  return { error: "no candidate dcg binary could be started (fail-closed)" };
}

// ── Denial exemptions: scratch roots and the Local Tracker ─────────────────
// DCG is an accident guard and nono bounds writes, so inside an agent's own
// scratch roots the removal and truncating-redirect families stand down, and
// the Local Tracker (ADR 0006) writes under <git-dir>/specs/ freely. Every
// check is lexical: a symlink that escapes a scratch root is accepted.

// The per-thread bb storage and the session TMPDIR the launcher exports.
function scratchRoots() {
  const roots = [];
  for (const name of ["BB_THREAD_STORAGE", "CLAUDE_CODE_TMPDIR", "TMPDIR"]) {
    const value = process.env[name];
    if (typeof value === "string" && value.startsWith("/")) roots.push(normalize(value).replace(/\/+$/, ""));
  }
  return [...new Set(roots)].filter((root) => root !== "/");
}

// The deny rules an exemption may soften, and nothing else: the removal and
// truncating-redirect families, plus the git-internals write rules the Local
// Tracker's specs live under. Every git rule stays untouched. dcg honours no
// exempt_target_globs for any of these, so the guard core is the exemption.
const SCRATCH_EXEMPT_RULES = new Set([
  "core.filesystem:rm-rf-general",
  "core.filesystem:rm-recursive-general",
  "core.filesystem:rm-rf-root-home",
  "core.filesystem:rm-recursive-root-home",
  "core.filesystem:rm-r-f-separate",
  "core.filesystem:rm-r-f-separate-root-home",
  "core.filesystem:rm-recursive-force-root-home",
  "core.filesystem:unlink-general",
  "core.filesystem:unlink-root-home",
  "core.filesystem:redirect-truncate-dynamic-path",
  "core.filesystem:redirect-truncate-root-home",
]);
const TRACKER_EXEMPT_RULES = new Set([
  "core.filesystem:redirect-truncate-git-internals-relative",
  "core.filesystem:redirect-append-git-internals-relative",
  "core.filesystem:git-internals-write",
  "core.filesystem:credential-file-write",
]);
const EXEMPTIBLE_RULES = new Set([...SCRATCH_EXEMPT_RULES, ...TRACKER_EXEMPT_RULES]);

const SEGMENT_BREAK_OPS = new Set([";", "&&", "||", "|", "&", "(", ")", "\n"]);
// The one command substitution the Local Tracker exemption recognises: the git
// common dir itself. Assembled apart so the source never holds a live shape.
const GIT_COMMON_SUB_RE = new RegExp("\\$\\(\\s*git\\s+rev-par" + "se\\s+--git-common-dir\\s*\\)");
const GIT_DIR_TOKEN_RE = /(^|\/)[^/]*\.git\/([\s\S]+)$/;

// Split a command into words: quote-aware, control operators become their own
// tokens, and each word records whether an escape or a single-quoted
// `$`/backtick made it opaque, and how many command or process substitutions
// it carries, in any quoting.
function splitWords(command) {
  const words = [];
  let cur = null;
  let quote = null;
  let i = 0;
  // from/to bound each word's source, so a segment is probed with its quoting.
  const start = () => (cur ||= { text: "", opaque: false, dynamic: false, subs: 0, op: false, from: i });
  const push = () => {
    if (cur) {
      cur.to = i;
      words.push(cur);
      cur = null;
    }
  };
  // Consume a substitution opaquely into the current word.
  const takeSubstitution = (from) => {
    let depth = 0;
    let j = from;
    while (j < command.length) {
      if (command[j] === "(") depth += 1;
      else if (command[j] === ")") {
        depth -= 1;
        if (depth === 0) break;
      }
      j += 1;
    }
    start();
    cur.dynamic = true;
    cur.subs += 1;
    cur.text += command.slice(from, Math.min(j + 1, command.length));
    return j + 1;
  };
  while (i < command.length) {
    const ch = command[i];
    if (quote === "'") {
      start();
      if (ch === "'") quote = null;
      else {
        if (ch === "$" || ch === "`") cur.opaque = true;
        cur.text += ch;
      }
      i += 1;
      continue;
    }
    if (quote === "\"") {
      start();
      if (ch === "\"") quote = null;
      else if (ch === "\\") {
        cur.opaque = true;
        if (i + 1 < command.length && "\"$`\\\n".includes(command[i + 1])) {
          cur.text += command[i + 1];
          i += 1;
        } else cur.text += ch;
      } else if (ch === "`") {
        cur.dynamic = true;
        cur.subs += 1;
        let j = i + 1;
        while (j < command.length && command[j] !== "`") j += 1;
        cur.text += command.slice(i, Math.min(j + 1, command.length));
        i = j;
      } else if (ch === "$" && command[i + 1] === "(") {
        i = takeSubstitution(i);
        continue;
      } else cur.text += ch;
      i += 1;
      continue;
    }
    if (ch === "'" || ch === "\"") {
      start();
      quote = ch;
      i += 1;
      continue;
    }
    if (ch === "\\" && i + 1 < command.length) {
      start();
      cur.opaque = true;
      cur.text += command[i + 1];
      i += 2;
      continue;
    }
    // A process substitution stays one dynamic word, never a segment break.
    if ((ch === "$" || ch === "<" || ch === ">") && command[i + 1] === "(") {
      i = takeSubstitution(i);
      continue;
    }
    if (ch === "`") {
      start();
      cur.dynamic = true;
      cur.subs += 1;
      let j = i + 1;
      while (j < command.length && command[j] !== "`") j += 1;
      cur.text += command.slice(i, Math.min(j + 1, command.length));
      i = j + 1;
      continue;
    }
    if (ch !== "\n" && /\s/.test(ch)) {
      push();
      i += 1;
      continue;
    }
    if (";|&()<>\n".includes(ch)) {
      push();
      const from = i;
      let op = ch;
      if ((ch === ">" || ch === "<" || ch === "&" || ch === "|") && command[i + 1] === ch) {
        op += ch;
        i += 1;
      }
      // An fd duplication like 2>&1 folds into one operator so its number is
      // never read as a target.
      if (op === ">" && command[i + 1] === "&") {
        let j = i + 2;
        while (j < command.length && command[j] >= "0" && command[j] <= "9") j += 1;
        if (j > i + 2) {
          op += command.slice(i + 1, j);
          i = j - 1;
        }
      }
      words.push({ text: op, literal: false, dynamic: false, op: true, from, to: i + 1 });
      i += 1;
      continue;
    }
    start();
    cur.text += ch;
    i += 1;
  }
  push();
  return words;
}

// Control-operator-separated word runs; an exemption must hold for every run,
// so an exempt target cannot smuggle in a second operation dcg would deny.
function splitSegments(words) {
  const segments = [];
  let current = [];
  for (const word of words) {
    if (word.op && SEGMENT_BREAK_OPS.has(word.text)) {
      segments.push(current);
      current = [];
      continue;
    }
    current.push(word);
  }
  segments.push(current);
  return segments.filter((segment) => segment.length > 0);
}

// In-command NAME=value words, so a target can be traced back through a
// variable the same command set.
function collectAssignments(words) {
  const assignments = new Map();
  for (const word of words) {
    if (word.op) continue;
    const match = word.text.match(/^([A-Za-z_][A-Za-z0-9_]*)=([\s\S]*)$/);
    if (!match) continue;
    if (!assignments.has(match[1])) assignments.set(match[1], new Set());
    // An opaque or substituted value is poisoned: "$'" fails every shape check.
    assignments.get(match[1]).add(word.opaque || word.dynamic ? "$'" : match[2]);
  }
  return assignments;
}

// Expand $NAME and ${NAME} through in-command assignments, then the guard's
// own environment. A name with conflicting assignment values, an unresolvable
// name, or anything past a plain expansion is an error: never a guess.
function expandValue(text, assignments, depth) {
  if (depth > 4) return { error: "expansion depth" };
  let out = "";
  let i = 0;
  while (i < text.length) {
    const ch = text[i];
    if (ch !== "$") {
      out += ch;
      i += 1;
      continue;
    }
    const match = text.slice(i).match(/^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/);
    if (!match) return { error: `cannot expand ${text}` };
    const name = match[1] || match[2];
    const assigned = assignments.get(name);
    let values;
    if (assigned) values = [...assigned];
    else if (typeof process.env[name] === "string") values = [process.env[name]];
    else return { error: `unknown variable ${name}` };
    const expanded = [];
    for (const value of values) {
      const inner = expandValue(value, assignments, depth + 1);
      if (inner.error) return inner;
      expanded.push(inner.value);
    }
    const unique = [...new Set(expanded)];
    if (unique.length > 1) return { error: `variable ${name} has conflicting values` };
    out += unique[0];
    i += match[0].length;
  }
  return { value: out };
}

const SCRATCH_VARS = new Set(["BB_THREAD_STORAGE", "CLAUDE_CODE_TMPDIR", "TMPDIR"]);
const LEADING_VAR_RE = /^\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/;

// True when a word is fully literal, or one leading scratch variable (or an
// earlier in-command variable whose every value passes) then a literal tail;
// never a `..` segment, a backtick, a backslash, or a second expansion.
function targetShapeOk(text, assignments, depth) {
  if (depth > 4 || /[`\\]/.test(text) || text.split("/").includes("..")) return false;
  if (!text.includes("$")) return true;
  const match = text.match(LEADING_VAR_RE);
  if (!match || text.slice(match[0].length).includes("$")) return false;
  const name = match[1] || match[2];
  const assigned = assignments.get(name);
  if (assigned) return [...assigned].every((value) => targetShapeOk(value, assignments, depth + 1));
  return SCRATCH_VARS.has(name);
}

function expandTarget(word, assignments) {
  if (word.opaque || word.dynamic || !targetShapeOk(word.text, assignments, 0)) return { error: "unverifiable target" };
  const expanded = expandValue(word.text, assignments, 0);
  if (expanded.error) return expanded;
  return { value: expandHome(expanded.value) };
}

function wordShapeOk(word, assignments) {
  return !word.opaque && !word.dynamic && targetShapeOk(word.text, assignments, 0);
}

// True when every write target of the run resolves under a scratch root.
function scratchTargetsExempt(words, assignments) {
  const roots = scratchRoots();
  if (roots.length === 0) return false;
  const targets = segmentWriteTargets(words, assignments);
  if (!targets || targets.length === 0) return false;
  for (const target of targets) {
    const expanded = expandTarget(target, assignments);
    if (expanded.error) return false;
    if (!expanded.value.startsWith("/")) return false;
    const absolute = normalize(expanded.value);
    if (!roots.some((root) => absolute.startsWith(`${root}/`))) return false;
  }
  return true;
}

// The whitelist: the only command words an exemption understands, each with
// the only flags it may carry. "" is a bare redirect. Any other command word
// or flag, cp/mv -t among them, gets no exemption.
const EXEMPT_COMMAND_FLAGS = {
  "": [],
  ":": [],
  cat: [],
  echo: ["-n", "-e"],
  printf: [],
  rm: ["-r", "-f", "-rf", "-fr"],
  unlink: [],
  tee: ["-a"],
  cp: ["-r", "-R", "-p", "-a"],
  mv: ["-f"],
};
// The commands whose every non-flag argument counts as a write target; cp/mv
// sources count too, which only narrows the exemption.
const FILE_ARG_COMMANDS = new Set(["rm", "unlink", "tee", "cp", "mv"]);
const FD_DUP_RE = /^>&\d+$/;

// Every write target of a segment: redirect targets plus the file arguments of
// a file-writing command. Null unless the segment is a whitelisted command
// with whitelisted flags, any leading assignment is fully literal, every
// other word passes the literal-or-scratch-variable shape, and a printf
// format is fully literal. Targets are left to the caller's root check.
function segmentWriteTargets(words, assignments) {
  const args = [];
  const targets = [];
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i];
    if (!word.op) {
      args.push(word);
      continue;
    }
    if (FD_DUP_RE.test(word.text)) continue;
    if (word.text !== ">" && word.text !== ">>" && word.text !== "<") return null;
    const next = words[i + 1];
    if (!next || next.op) return null;
    i += 1;
    if (word.text === "<") args.push({ ...next, input: true });
    else targets.push(next);
  }
  const plain = [];
  let k = 0;
  while (k < args.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(args[k].text)) {
    if (args[k].text.includes("$")) return null;
    plain.push(args[k]);
    k += 1;
  }
  const rest = args.slice(k);
  const inputs = rest.filter((word) => word.input);
  const operands = rest.filter((word) => !word.input);
  plain.push(...inputs);
  const cmdWord = operands.shift();
  const cmd = cmdWord ? cmdWord.text : "";
  if (cmdWord) plain.push(cmdWord);
  if (!Object.hasOwn(EXEMPT_COMMAND_FLAGS, cmd) || (cmdWord && cmd === "")) return null;
  let format = cmd === "printf";
  for (const word of operands) {
    if (word.text.startsWith("-")) {
      if (word.opaque || word.dynamic || !EXEMPT_COMMAND_FLAGS[cmd].includes(word.text)) return null;
      continue;
    }
    if (format) {
      if (word.text.includes("$")) return null;
      format = false;
    }
    if (FILE_ARG_COMMANDS.has(cmd)) targets.push(word);
    else plain.push(word);
  }
  if (!plain.every((word) => wordShapeOk(word, assignments))) return null;
  return targets;
}

// True when one target sits under <git-dir>/specs/: a path with a .git shape
// whose tail is under specs, or the common-dir substitution with a /specs
// tail. Any other expansion, or that substitution anywhere but the start, is
// never exempt.
function trackerTargetUnderSpecs(word) {
  if (word.opaque || word.text.includes("`")) return false;
  const sub = word.text.match(GIT_COMMON_SUB_RE);
  if (sub) {
    if (sub.index !== 0 || word.subs !== 1) return false;
    const rest = word.text.slice(sub[0].length);
    if (!rest || rest.includes("$")) return false;
    const tail = normalize(rest);
    return tail === "/specs" || tail.startsWith("/specs/");
  }
  if (word.dynamic || word.text.includes("$")) return false;
  const gitDir = word.text.match(GIT_DIR_TOKEN_RE);
  if (!gitDir) return false;
  const tail = normalize(gitDir[2]);
  return tail === "specs" || tail.startsWith("specs/");
}

// The tracker exemption holds only when every write target of the run
// resolves under <git-dir>/specs/: one exempt target must not carry a
// protected write along in the same segment.
function trackerSegmentExempt(words, assignments) {
  const targets = segmentWriteTargets(words, assignments);
  if (!targets || targets.length === 0) return false;
  return targets.every((target) => trackerTargetUnderSpecs(target));
}

// An exemption holds only when every segment of the command clears on its own:
// dcg reports one rule per command, so an exempt target must not hide a second
// operation dcg would deny by another rule.
function denialExempt(command, cwd) {
  // A segment sees only the assignments of the segments before it.
  const assignments = new Map();
  for (const segment of splitSegments(splitWords(command))) {
    const probe = probeDcg(command.slice(segment[0].from, segment[segment.length - 1].to), cwd);
    if (probe.error || !probe.verdict) return false;
    const decision = probe.verdict.decision;
    if (decision !== "allow") {
      const rule = probe.verdict.rule_id;
      if (decision !== "deny" || typeof rule !== "string" || !EXEMPTIBLE_RULES.has(rule)) return false;
      const exempt =
        (TRACKER_EXEMPT_RULES.has(rule) && trackerSegmentExempt(segment, assignments)) ||
        (SCRATCH_EXEMPT_RULES.has(rule) && scratchTargetsExempt(segment, assignments));
      if (!exempt) return false;
    }
    for (const [name, values] of collectAssignments(segment)) {
      if (!assignments.has(name)) assignments.set(name, new Set());
      for (const value of values) assignments.get(name).add(value);
    }
  }
  return true;
}

// Fail closed: no startable dcg, or no parsable verdict, blocks the command.
export function dcgBlockReason(command, cwd) {
  if (typeof command !== "string" || command.length === 0) return null;
  const probe = probeDcg(command, cwd);
  if (probe.error)
    return `Blocked by DCG: ${probe.error}. Operator terminal: install/repair dcg, e.g. mise install github:Dicklesworthstone/destructive_command_guard`;
  const { result, verdict } = probe;
  const decision = verdict && verdict.decision;
  if (decision === "deny" || decision === "ask" || decision === "indeterminate") {
    const rule = verdict && verdict.rule_id;
    if (typeof rule === "string" && EXEMPTIBLE_RULES.has(rule) && denialExempt(command, cwd)) return null;
    const approval = dcgApprovalCommand(rule, command);
    if (!approval)
      return `${(verdict && verdict.reason) || "Blocked by DCG (no rule id)"}\n\nRule: (none reported)\nApproval: not rule-approvable; operator terminal: dcg explain '<command>'`;
    return `${(verdict && verdict.reason) || `Blocked by DCG (${rule})`}\n\nRule: ${rule}\nApproval (operator terminal, not the agent): ${approval}; see: dcg explain`;
  }
  if (decision === "allow") return null;
  if (result.status === 0) return "Blocked by DCG: dcg exited 0 without a verdict (fail-closed).";
  return `Blocked by DCG: dcg ended without a verdict (exit ${result.status}${result.signal ? ` signal ${result.signal}` : ""}; fail-closed).`;
}


// Tool-axis write floors (Bash writes never reach here): lexical and symlink-resolved shapes, case-folded for APFS.
const WRITE_AXIS_FLOORS = [
  {
    rule: "chezmoi.custom:git-axis-write",
    verdict: "is git hook-persistence — writing git's config (config or config.worktree) can point core.hooksPath/include.path at code git runs, a hooks-dir write IS that code",
    patterns: [
      /(^|\/)\.git$/i,
      /(^|\/)[^/]*\.git(?:\/(?:modules|worktrees)\/.+)?\/(?:config|config\.worktree)$/i,
      /(^|\/)[^/]*\.git(?:\/(?:modules|worktrees)\/.+)?\/hooks(\/|$)/i,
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
      /(^|\/)\.pi(\/|$)/i,
      /(^|\/)(?:\.config\/claude|\.claude)\/(?:(?:hooks|agents)(\/|$)|settings(?:\.local)?\.json$)/i,
      /(^|\/)(?:\.config\/pi|\.pi)\/agent\/(?:(?:extensions|agents)(\/|$)|settings\.json$|config\.yml$|mcp\.json$|SYSTEM\.md$|APPEND_SYSTEM\.md$|models\.json$|models\.yml$|auth\.json$)/i,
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
