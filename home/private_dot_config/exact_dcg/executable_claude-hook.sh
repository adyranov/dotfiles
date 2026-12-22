#!/usr/bin/env bash
# Claude hook wrapper: the shared dispatcher owns the fail-closed contract;
# a copied wrapper without it still fails closed, because Claude blocks only
# on exit 2.
set -euo pipefail
dir="${BASH_SOURCE[0]%/*}"
if [ -r "$dir/dcg-hook.sh" ]; then
  # shellcheck source=/dev/null
  . "$dir/dcg-hook.sh" claude
fi
printf 'Blocked by DCG: the dcg hook dispatcher is missing\n' >&2
exit 2
