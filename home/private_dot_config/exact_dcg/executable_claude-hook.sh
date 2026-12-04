#!/usr/bin/env bash
# Claude blocks only on exit 2, so a missing node or a crashing guard must exit 2 too.
set -euo pipefail

node_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/node"
node="$node_dir/lts/bin/node"
[ -x "$node" ] || node="$node_dir/latest/bin/node"
[ -x "$node" ] || node="$(command -v node || true)"
if [ ! -x "$node" ]; then
  printf 'Blocked by DCG: node missing\n' >&2
  exit 2
fi

if ! env -u NODE_OPTIONS "$node" "${BASH_SOURCE[0]%/*}/claude-guard.mjs"; then
  exit 2
fi
