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
// tokens, and each word records whether a quoted or escaped `$`/backtick made
// it opaque, and how many command substitutions it carries.
function splitWords(command) {
  const words = [];
  let cur = null;
  let quote = null;
  const start = () => (cur ||= { text: "", opaque: false, dynamic: false, subs: 0, op: false });
  const push = () => {
    if (cur) {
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
  let i = 0;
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
      else if (ch === "\\" && i + 1 < command.length && "\"$`\\n".includes(command[i + 1])) {
        if (command[i + 1] === "$" || command[i + 1] === "`") cur.opaque = true;
        cur.text += command[i + 1];
        i += 1;
      } else if (ch === "`") {
        cur.dynamic = true;
        cur.subs += 1;
      }
      else if (ch === "$" && command[i + 1] === "(") {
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
      if (command[i + 1] === "$" || command[i + 1] === "`") cur.opaque = true;
      cur.text += command[i + 1];
      i += 2;
      continue;
    }
    if (ch === "$" && command[i + 1] === "(") {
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
    if (/\s/.test(ch)) {
      push();
      i += 1;
      continue;
    }
    if (";|&()<>\n".includes(ch)) {
      push();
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
      words.push({ text: op, literal: false, dynamic: false, op: true });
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

// True when a target is fully literal, or one leading scratch variable (or an
// in-command variable whose every value passes) then a literal tail; never a
// `..` segment, a backtick, or a second expansion.
function targetShapeOk(text, assignments, depth) {
  if (depth > 4 || text.includes("`") || text.split("/").includes("..")) return false;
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

// Every truncating or appending-redirect target of a word run, or null when a
// redirect has no readable target word.
function redirectTargets(words) {
  const targets = [];
  for (let i = 0; i < words.length; i += 1) {
    if (words[i].op && (words[i].text === ">" || words[i].text === ">>")) {
      const next = words[i + 1];
      if (!next || next.op) return null;
      targets.push(next);
    }
  }
  return targets;
}

// Every removal target of a word run across rm and unlink runs, or null when a
// run meets an operator or a substitution the target check cannot resolve.
function removalTargets(words) {
  const targets = [];
  let run = null;
  for (const word of words) {
    if (word.op) {
      if (run && !SEGMENT_BREAK_OPS.has(word.text)) return null;
      run = null;
      continue;
    }
    const base = word.text.split("/").pop();
    if (!run && (base === "rm" || base === "unlink")) {
      run = base;
      continue;
    }
    if (!run) continue;
    if (word.dynamic) return null;
    if (word.text.startsWith("-")) continue;
    targets.push(word);
    if (run === "unlink") run = null; // unlink takes exactly one target
  }
  return targets;
}

// True when every write target of the run resolves under a scratch root.
function scratchTargetsExempt(words, assignments) {
  const roots = scratchRoots();
  if (roots.length === 0) return false;
  const targets = segmentWriteTargets(words);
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

// The writers whose file arguments the target checks understand, and the
// commands whose only writes are the redirect and removal targets; any other
// command word fails closed.
const FILE_WRITERS = new Set(["tee", "cp", "mv", "perl"]);
const REDIRECT_WRITERS = new Set(["", ":", "echo", "printf", "cat", "rm", "unlink"]);
const REDIRECT_OPS = new Set([">", ">>", "<", "<<"]);

// Flags each writer takes that name no file; any other flag fails closed.
const WRITER_PLAIN_FLAGS = {
  tee: /^-a$/,
  cp: /^-[afinprRv]+$/,
  mv: /^-[finv]+$/,
  perl: /^-(?:0?pi|i)$/,
};
// A perl -e script that can do more than rewrite the in-place lines.
const PERL_UNSAFE_SCRIPT_RE = /open|system|exec|`|qx|unlink|rename|>|eval|require|\bdo\b|syscall|link|truncate/;

// Every file argument of a known writer run, with a cp/mv target directory
// counted as a file argument. Empty for a redirect-only command, null for an
// unknown or unreadable command word, a flag the writer table does not list,
// or a perl run other than an in-place edit by a plain -e script.
function writerTargets(words) {
  const args = words.filter((word, i) => !word.op && !(i > 0 && words[i - 1].op && REDIRECT_OPS.has(words[i - 1].text)));
  while (args.length > 0 && /^[A-Za-z_][A-Za-z0-9_]*=/.test(args[0].text)) args.shift();
  if (args.length > 0 && (args[0].opaque || args[0].dynamic || args[0].text.includes("$"))) return null;
  const cmd = args.length === 0 ? "" : args[0].text.split("/").pop();
  if (REDIRECT_WRITERS.has(cmd)) return [];
  if (!FILE_WRITERS.has(cmd)) return null;
  const targets = [];
  let inPlace = false;
  let script = false;
  for (let i = 1; i < args.length; i += 1) {
    const word = args[i];
    const text = word.text;
    if (!text.startsWith("-")) {
      targets.push(word);
      continue;
    }
    if (word.opaque || word.dynamic) return null;
    if (WRITER_PLAIN_FLAGS[cmd].test(text)) {
      if (cmd === "perl") inPlace = true;
      continue;
    }
    if (cmd === "perl" && text === "-e") {
      const body = args[i + 1];
      if (!body || body.opaque || body.dynamic || PERL_UNSAFE_SCRIPT_RE.test(body.text)) return null;
      script = true;
      i += 1;
      continue;
    }
    if (cmd === "cp" || cmd === "mv") {
      const attached = text.match(/^(?:-t|--target-directory=)(.+)$/);
      if (attached) {
        targets.push({ ...word, text: attached[1] });
        continue;
      }
      if ((text === "-t" || text === "--target-directory") && args[i + 1]) {
        targets.push(args[i + 1]);
        i += 1;
        continue;
      }
    }
    return null;
  }
  if (cmd === "perl" && !(inPlace && script)) return null;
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

// Every write target of a segment: redirect targets, removal targets and the
// file arguments of a known writer. Null when any family is unreadable or the
// command word is not a known writer.
function segmentWriteTargets(words) {
  const redirects = redirectTargets(words);
  const removals = removalTargets(words);
  const writers = writerTargets(words);
  if (redirects === null || removals === null || writers === null) return null;
  return [...redirects, ...removals, ...writers];
}

// The tracker exemption holds only when every write target of the run
// resolves under <git-dir>/specs/: one exempt target must not carry a
// protected write along in the same segment.
function trackerSegmentExempt(words) {
  const targets = segmentWriteTargets(words);
  if (!targets || targets.length === 0) return false;
  return targets.every((target) => trackerTargetUnderSpecs(target));
}

// An exemption holds only when every segment of the command clears on its own:
// dcg reports one rule per command, so an exempt target must not hide a second
// operation dcg would deny by another rule.
function denialExempt(command, cwd) {
  const words = splitWords(command);
  const assignments = collectAssignments(words);
  for (const segment of splitSegments(words)) {
    const probe = probeDcg(
      segment.map((word) => word.text).join(" "),
      cwd,
    );
    if (probe.error || !probe.verdict) return false;
    const decision = probe.verdict.decision;
    if (decision === "allow") continue;
    const rule = probe.verdict.rule_id;
    if (decision !== "deny" || typeof rule !== "string" || !EXEMPTIBLE_RULES.has(rule)) return false;
    if (TRACKER_EXEMPT_RULES.has(rule) && trackerSegmentExempt(segment)) continue;
    if (SCRATCH_EXEMPT_RULES.has(rule) && scratchTargetsExempt(segment, assignments)) continue;
    return false;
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
