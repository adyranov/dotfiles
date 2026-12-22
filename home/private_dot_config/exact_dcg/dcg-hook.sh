# shellcheck shell=bash
# Shared fail-closed dispatcher for the DCG hook wrappers (claude, agy, codex);
# never run directly by a harness. One harness's contract per call:
#   claude — blocks only on exit 2, so a missing runtime or a crashing guard
#            exits 2 with the reason on stderr and no verdict on stdout.
#   agy    — fails open on a hook error, so the deny verdict is printed here
#            and the exit stays 0.
#   codex  — continues past a failing hook unless onFailure = "block", so the
#            block verdict is printed here and the exit stays 0.
set -euo pipefail

harness="${1:-}"
dir="${BASH_SOURCE[0]%/*}"

case "$harness" in
claude)
  exit_code=2
  node_reason="Blocked by DCG: node missing"
  ;;
agy)
  decision="deny"
  exit_code=0
  node_reason="Blocked by DCG: node missing (the agy guard cannot run; fail-closed)"
  ;;
codex)
  decision="block"
  exit_code=0
  node_reason="Blocked by DCG: node missing (the codex guard cannot run; fail-closed)"
  ;;
*)
  printf 'dcg-hook: unknown harness %q\n' "$harness" >&2
  exit 2
  ;;
esac

# A verdict rides on stdout only where the harness reads one; claude reads the
# exit code and stderr alone.
deny() {
  if [ -n "${decision:-}" ]; then
    printf '{"decision":"%s","reason":"%s"}\n' "$decision" "$1"
  else
    printf '%s\n' "$1" >&2
  fi
  exit "$exit_code"
}

# The node lookup is shared with the guard wrappers; a dispatcher whose helper
# file is missing degrades to PATH and still fails closed.
node=""
lib="$dir/lib-node.sh"
if [ -r "$lib" ]; then
  # shellcheck source=/dev/null
  . "$lib"
else
  node="$(command -v node || true)"
fi
if [ ! -x "$node" ]; then
  deny "$node_reason"
fi

guard="$dir/$harness-guard.mjs"
if [ "$harness" = claude ]; then
  # Claude's guard prints its own reason and exits 2 on a block, so its stdout
  # and stderr pass through untouched.
  if ! env -u NODE_OPTIONS "$node" "$guard"; then
    exit 2
  fi
  exit 0
fi

if ! out="$(env -u NODE_OPTIONS "$node" "$guard")"; then
  deny "Blocked by DCG: the $harness guard exited without a verdict (fail-closed)"
fi
[ -z "$out" ] || printf '%s\n' "$out"
exit 0
