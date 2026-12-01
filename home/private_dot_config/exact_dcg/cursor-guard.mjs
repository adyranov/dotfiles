// cursor-guard: Cursor's beforeShellExecution hook, living inside read-only
// ~/.config/dcg/ (~/.cursor/hooks.json points at this absolute path and cannot
// rewrite it from inside the sandbox). Cursor sends {command, cwd, sandbox} on
// stdin and reads {permission: allow|deny|ask} on stdout; only "deny" is
// enforced on the pinned build, so this hook never answers "ask". The command
// decision is the same `dcg hook --robot --batch` pipeline Claude and pi use,
// imported from guard-core. Fail closed: a malformed payload, a missing dcg or
// any thrown error answers deny, and the process still exits 0 because Cursor's
// contract reads the JSON, not the exit code.
import { readFileSync } from "node:fs";
import { dcgBlockReason } from "./guard-core.mjs";

function answer(permission) {
  process.stdout.write(`${JSON.stringify({ permission })}\n`);
}

function reasonFor(input) {
  if (!input || typeof input.command !== "string" || input.command.length === 0)
    throw new Error("payload carries no command");
  return dcgBlockReason(input.command, input.cwd);
}

try {
  const reason = reasonFor(JSON.parse(readFileSync(0, "utf8")));
  if (reason) {
    console.error(reason);
    answer("deny");
  } else {
    answer("allow");
  }
} catch (err) {
  console.error(`[dcg] beforeShellExecution hook internal error (fail closed): ${err && err.message ? err.message : err}`);
  answer("deny");
}
