#!/usr/bin/env bash
# codex hook wrapper: the shared dispatcher owns the fail-closed contract;
# a copied wrapper without it still blocks, because codex continues past a
# failing hook unless onFailure = "block".
set -euo pipefail
dir="${BASH_SOURCE[0]%/*}"
if [ -r "$dir/dcg-hook.sh" ]; then
  # shellcheck source=/dev/null
  . "$dir/dcg-hook.sh" codex
fi
printf '{"decision":"block","reason":"Blocked by DCG: the dcg hook dispatcher is missing (fail-closed)"}\n'
exit 0
