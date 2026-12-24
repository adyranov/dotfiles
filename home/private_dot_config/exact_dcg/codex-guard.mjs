// codex PreToolUse hook. Codex defaults to continuing past a failing hook, so
// its config pairs this with onFailure = "block"; every undecidable path still
// prints a block decision on stdout and exits 0, the agy shape.
import { readFileSync } from "node:fs";
import { dcgBlockReason, fileWritesBlockReason } from "./guard-core.mjs";

// codex serializes both guarded tools' payload as tool_input.command: Bash a
// string array, apply_patch the freeform patch text.
// Quote each argv element so dcg sees the token boundaries the shell would; a bare `~` stays literal so tilde rules still fire.
function shellQuote(arg) {
  const text = String(arg);
  return /^[\w@%+=:,./~-]+$/.test(text) ? text : `'${text.split("'").join("'\\''")}'`;
}

function commandText(value) {
  if (Array.isArray(value)) return value.map(shellQuote).join(" ");
  return typeof value === "string" ? value : null;
}

// The guarded shapes of a patch are its per-file headers plus the Move to
// target; a patch without one carries no path the floors can check, which
// fileWritesBlockReason fails closed.
function patchPaths(text) {
  const paths = [];
  for (const line of text.split("\n")) {
    const match = line.match(/^\*\*\* (?:Update|Add|Delete) File: (.+)$/);
    if (match) paths.push(match[1].trim());
    const move = line.match(/^\*\*\* Move to: (.+)$/);
    if (move) paths.push(move[1].trim());
  }
  return paths;
}

// A null reason means the call is allowed: codex runs it without a verdict.
function decide(reason) {
  if (!reason) return;
  process.stdout.write(`${JSON.stringify({ decision: "block", reason })}\n`);
}

function main() {
  const input = JSON.parse(readFileSync(0, "utf8"));
  const toolInput = (input && input.tool_input) || {};
  const command = commandText(toolInput.command);
  let reason = null;
  if (input && input.tool_name === "Bash") {
    // Fail closed: an unreadable command payload never reaches dcg, which
    // answers null (allow) for a non-string.
    if (command === null)
      reason = `Blocked by DCG: Bash tool call carries an unreadable command payload (type ${typeof toolInput.command}); the guard cannot check it (fail-closed).`;
    else if (command.length === 0)
      reason = "Blocked by DCG: Bash tool call carries an empty command payload; the guard cannot check it (fail-closed).";
    else reason = dcgBlockReason(command, input.cwd);
  } else if (input && input.tool_name === "apply_patch")
    reason = fileWritesBlockReason(command ? patchPaths(command) : [], input.cwd, "apply_patch");
  else
    reason = `Blocked by DCG: unexpected tool_name ${(input && input.tool_name) === undefined ? "(missing)" : JSON.stringify(input && input.tool_name)} reached the codex guard (fail-closed).`;
  decide(reason);
}

try {
  main();
} catch (err) {
  decide(`Blocked by DCG: codex PreToolUse hook internal error (fail closed): ${err && err.message ? err.message : err}`);
}
