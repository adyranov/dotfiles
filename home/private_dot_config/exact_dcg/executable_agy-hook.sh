#!/usr/bin/env bash
# agy ignores the exit status of a PreToolUse hook - it fails open - so a missing runtime
# or a crashing guard must print the deny verdict itself and still exit 0.
set -euo pipefail

deny() {
  printf '{"decision":"deny","reason":"%s"}\n' "$1"
  exit 0
}

node_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/node"
node="$node_dir/lts/bin/node"
[ -x "$node" ] || node="$node_dir/latest/bin/node"
[ -x "$node" ] || node="$(command -v node || true)"
if [ ! -x "$node" ]; then
  deny "Blocked by DCG: node missing (the agy guard cannot run; fail-closed)"
fi

if ! out="$(env -u NODE_OPTIONS "$node" "${BASH_SOURCE[0]%/*}/agy-guard.mjs")"; then
  deny "Blocked by DCG: the agy guard exited without a verdict (fail-closed)"
fi
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
