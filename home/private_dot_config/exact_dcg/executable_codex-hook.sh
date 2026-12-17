#!/usr/bin/env bash
# codex continues past a failing hook unless its config sets onFailure = "block", and a
# missing runtime or a crashing guard must print the block verdict itself and still
# exit 0, so both levers hold even if one config edit is lost.
set -euo pipefail

deny() {
  printf '{"decision":"block","reason":"%s"}\n' "$1"
  exit 0
}

node_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/node"
node="$node_dir/lts/bin/node"
[ -x "$node" ] || node="$node_dir/latest/bin/node"
[ -x "$node" ] || node="$(command -v node || true)"
if [ ! -x "$node" ]; then
  deny "Blocked by DCG: node missing (the codex guard cannot run; fail-closed)"
fi

if ! out="$(env -u NODE_OPTIONS "$node" "${BASH_SOURCE[0]%/*}/codex-guard.mjs")"; then
  deny "Blocked by DCG: the codex guard exited without a verdict (fail-closed)"
fi
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
