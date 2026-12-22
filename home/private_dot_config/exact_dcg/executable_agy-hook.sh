#!/usr/bin/env bash
# agy hook wrapper: the shared dispatcher owns the fail-closed contract;
# a copied wrapper without it still denies, because agy fails open on a hook
# error and ignores the exit status.
set -euo pipefail
dir="${BASH_SOURCE[0]%/*}"
if [ -r "$dir/dcg-hook.sh" ]; then
  # shellcheck source=/dev/null
  . "$dir/dcg-hook.sh" agy
fi
printf '{"decision":"deny","reason":"Blocked by DCG: the dcg hook dispatcher is missing (fail-closed)"}\n'
exit 0
