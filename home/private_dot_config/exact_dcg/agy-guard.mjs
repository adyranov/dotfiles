// agy PreToolUse hook. agy fails open when a hook errors, so every undecidable
// path prints a deny decision on stdout and exits 0 instead.
import { readFileSync } from "node:fs";
import { dcgBlockReason, fileWriteBlockReason } from "./guard-core.mjs";

const FILE_WRITE_TOOLS = ["write_file", "edit_file"];
// agy serializes tool args with exported Go field names (cf. args.CommandLine),
// so `Path` is the name that actually arrives; the lowercase shapes are kept for
// any caller that uses them, and the exported ones are checked first.
const PATH_KEYS = ["Path", "FilePath", "path", "file_path", "filePath"];

function writeToolPath(args) {
  for (const key of PATH_KEYS) {
    const value = args[key];
    if (typeof value === "string" && value.length > 0) return value;
  }
  return null;
}

// A null reason means the call is allowed: agy runs it without a verdict.
function decide(reason) {
  if (!reason) return;
  process.stdout.write(`${JSON.stringify({ decision: "deny", reason })}\n`);
}

function main() {
  const input = JSON.parse(readFileSync(0, "utf8"));
  const call = (input && input.toolCall) || {};
  const args = call.args || {};
  let reason = null;
  if (call.name === "run_command") reason = dcgBlockReason(args.CommandLine, input.cwd);
  else if (FILE_WRITE_TOOLS.includes(call.name)) reason = fileWriteBlockReason(writeToolPath(args), input.cwd);
  decide(reason);
}

try {
  main();
} catch (err) {
  decide(`Blocked by DCG: agy PreToolUse hook internal error (fail closed): ${err && err.message ? err.message : err}`);
}
