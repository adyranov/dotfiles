#!/usr/bin/env bash
# agy ignores the exit status of a PreToolUse hook - it fails open - so a missing runtime
# or a crashing guard must print the deny verdict itself and still exit 0.
set -euo pipefail

deny() {
  printf '{"decision":"deny","reason":"%s"}\n' "$1"
  exit 0
}

# The node lookup is shared with the other hook wrappers; a wrapper whose
# helper file is missing degrades to PATH and still fails closed.
node=""
lib="${BASH_SOURCE[0]%/*}/lib-node.sh"
if [ -r "$lib" ]; then
  # shellcheck source=/dev/null
  . "$lib"
else
  node="$(command -v node || true)"
fi
if [ ! -x "$node" ]; then
  deny "Blocked by DCG: node missing (the agy guard cannot run; fail-closed)"
fi

if ! out="$(env -u NODE_OPTIONS "$node" "${BASH_SOURCE[0]%/*}/agy-guard.mjs")"; then
  deny "Blocked by DCG: the agy guard exited without a verdict (fail-closed)"
fi
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
