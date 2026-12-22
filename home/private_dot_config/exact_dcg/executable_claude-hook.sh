#!/usr/bin/env bash
# Claude blocks only on exit 2, so a missing node or a crashing guard must exit 2 too.
set -euo pipefail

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
  printf 'Blocked by DCG: node missing\n' >&2
  exit 2
fi

if ! env -u NODE_OPTIONS "$node" "${BASH_SOURCE[0]%/*}/claude-guard.mjs"; then
  exit 2
fi
