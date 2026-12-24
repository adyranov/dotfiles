#!/usr/bin/env sh
# The Paseo adapter for the ship-app contract (../../references/app-contract.md).
set -eu

# shellcheck disable=SC1007
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# config.env is the one rendered file; env vars win over it, it wins over the
# built-in defaults below.
# shellcheck source=/dev/null
[ -f "$here/../../config.env" ] && . "$here/../../config.env"

PASEO_BIN=${PASEO_BIN:-paseo}

detect() {
  if "$PASEO_BIN" status >/dev/null 2>&1; then
    return 0
  fi
  printf "paseo: no daemon answers; start one with: paseo daemon start\n" >&2
  return 1
}

spawn() {
  # The dispatcher parses and normalizes the spawn once and hands the result
  # over as the environment; this adapter never parses options or a base ref.
  role=${SHIP_ROLE:-}
  harness=${SHIP_HARNESS:-}
  model=${SHIP_MODEL:-}
  effort=${SHIP_EFFORT:-}
  base_ref=${SHIP_BASE_REF:-}
  branch=${SHIP_BRANCH:-}
  title=${SHIP_TITLE:-}
  prompt_file=${SHIP_PROMPT_FILE:-}
  schema_file=${SHIP_SCHEMA_FILE:-}

  # Paseo's provider ids differ from the harness names only for agy, which is
  # the built-in antigravity provider.
  provider=$harness
  [ "$harness" != agy ] || provider=antigravity

  prompt=$prompt_file
  if [ -n "$schema_file" ]; then
    # Paseo 0.21.1 rejects --output-schema combined with --no-wait, and this
    # spawn always runs --no-wait: the schema rides the prompt instead, and
    # the reply is asked for as exactly that JSON.
    tmp=$(mktemp)
    cat "$prompt_file" >"$tmp"
    printf '\n\nReply with exactly this JSON and nothing else:\n%s\n' \
      "$(cat "$schema_file")" >>"$tmp"
    trap 'rm -f "$tmp"' EXIT
    prompt=$tmp
  fi

  set -- run --no-wait -q
  [ -z "$title" ] || set -- "$@" --title "$title"
  [ -z "$provider" ] || set -- "$@" --provider "$provider"
  # The thread runs inside nono + dcg and an interactive permission dialog
  # would stall it forever: every provider with an unattended mode gets one.
  # pi has no modes.
  case $provider in
  claude) set -- "$@" --mode bypassPermissions ;;
  antigravity | codex) set -- "$@" --mode full-access ;;
  esac
  [ -z "$model" ] || set -- "$@" --model "$model"
  [ -z "$effort" ] || set -- "$@" --thinking "$effort"
  [ -z "$role" ] || set -- "$@" --label "role=$role"
  set -- "$@" --env "SHIP_APP=paseo"
  # The orchestrator's own agent id is this thread's parent: forwarding it is
  # what makes the thread's ask-parent reach back.
  [ -z "${PASEO_AGENT_ID:-}" ] || set -- "$@" --env "PASEO_PARENT_ID=$PASEO_AGENT_ID"
  [ -z "${SHIP_RUN_ID:-}" ] || set -- "$@" --label "ship-run=$SHIP_RUN_ID"
  if [ -n "$branch" ]; then
    # A writer thread gets its own worktree off the base.
    set -- "$@" --new-workspace worktree --worktree-mode branch-off \
      --new-branch "$branch"
    [ -z "$base_ref" ] || set -- "$@" --base "$base_ref"
  else
    case $role in
    checker | reviewer)
      # A read-only role takes no worktree and no branch of its own: it runs
      # in the caller's workspace — --cwd pins it even when no base ref is
      # named — and reads the diffs with git diff / git show, so no
      # throwaway branch is ever made.
      set -- "$@" --cwd "$PWD"
      ;;
    *)
      if [ -n "$base_ref" ]; then
        printf 'paseo: spawn with a base and no branch needs --role checker or reviewer\n' >&2
        return 2
      fi
      ;;
    esac
  fi
  set -- "$@" "$(cat "$prompt")"
  "$PASEO_BIN" "$@"
}

model() {
  id=$1
  m=$("$PASEO_BIN" inspect --json "$id" 2>/dev/null |
    jq -r '.model // .agent.model // empty' 2>/dev/null) || m=""
  if [ -n "$m" ]; then
    printf '%s\n' "$m"
    return 0
  fi
  # On Paseo 0.21.1 inspect --json may omit .model while the table prints a
  # Model field: read that before the log fallback.
  m=$("$PASEO_BIN" inspect "$id" 2>/dev/null |
    sed -n 's/^[[:space:]]*[Mm]odel[:[:space:]][:[:space:]]*//p' | head -n 1) || m=""
  if [ -n "$m" ]; then
    printf '%s\n' "$m"
    return 0
  fi
  # The table carries no model field on older releases: the log names it.
  "$PASEO_BIN" logs "$id" --tail 40 2>/dev/null | grep -i -m1 model
}

wait() {
  id=$1
  shift
  timeout=""
  while [ $# -gt 0 ]; do
    case $1 in
    --timeout)
      timeout=$2
      shift 2
      ;;
    *) shift ;;
    esac
  done
  if [ -n "$timeout" ]; then
    "$PASEO_BIN" wait "$id" --timeout "$timeout"
  else
    "$PASEO_BIN" wait "$id"
  fi
}

output() {
  # The final assistant text alone: raw log lines break the callers that parse
  # one JSON object out of this (ship-verdict) and bloat orchestrator context.
  out=$("$PASEO_BIN" logs "$1" --json --tail 200 2>/dev/null |
    jq -r '[.items[]? | select(.type == "assistant_message") | .text] | last // empty') || out=""
  [ -n "$out" ] || {
    printf 'paseo: thread %s has no final assistant message yet\n' "$1" >&2
    return 1
  }
  printf '%s\n' "$out"
}

stop() {
  "$PASEO_BIN" stop "$1"
}

# Archive the thread's workspace when it is a dedicated worktree: a finished
# worker would otherwise leave an empty worktree workspace in the sidebar. A
# read-only thread shares the caller's workspace ($PWD), whose Lane must never
# be archived from under the caller.
archive_dedicated_workspace() {
  id=$1
  ws_archived=0
  agent=$("$PASEO_BIN" ls --json 2>/dev/null |
    jq -c --arg id "$id" '[.[] | select(.id == $id)] | .[0] // empty') || agent=""
  [ -n "$agent" ] || return 0
  ws_id=$(printf '%s\n' "$agent" | jq -r '.workspaceId // empty') || ws_id=""
  cwd=$(printf '%s\n' "$agent" | jq -r '.cwd // empty') || cwd=""
  # A cwd the CLI reports under ~ is the caller's home-relative Lane, not a
  # dedicated worktree.
  case $cwd in
  \~/*) cwd=$HOME/${cwd#\~/} ;;
  esac
  [ -n "$ws_id" ] || return 0
  [ -n "$cwd" ] || return 0
  [ "$cwd" != "$PWD" ] || return 0
  "$PASEO_BIN" workspace archive "$ws_id" && ws_archived=1
}

delete() {
  archive_dedicated_workspace "$1"
  "$PASEO_BIN" delete "$1"
}

archive() {
  archive_dedicated_workspace "$1"
  # A workspace archive also archives the threads inside it, and a second
  # paseo archive on such a thread fails as already archived.
  [ "$ws_archived" = 1 ] || "$PASEO_BIN" archive "$1"
}

ask_parent() {
  message_file=""
  while [ $# -gt 0 ]; do
    case $1 in
    --message-file)
      message_file=$2
      shift 2
      ;;
    *)
      printf 'paseo: unknown ask-parent option %s\n' "$1" >&2
      return 2
      ;;
    esac
  done
  [ -n "$message_file" ] && [ -f "$message_file" ] || {
    printf 'paseo: ask-parent needs an existing --message-file\n' >&2
    return 2
  }
  # Paseo names a thread's parent only through its own environment variable;
  # no variable means no known parent, and that is a failure, never a no-op.
  [ -n "${PASEO_PARENT_ID:-}" ] || {
    printf 'paseo: PASEO_PARENT_ID is not set, so this thread has no parent to ask\n' >&2
    return 1
  }
  "$PASEO_BIN" send "$PASEO_PARENT_ID" --prompt-file "$message_file"
}

verb=${1:-}
[ -n "$verb" ] || {
  printf 'usage: paseo.sh <detect|spawn|model|wait|output|stop|delete|archive|ask-parent> ...\n' >&2
  exit 2
}
shift
if [ "$verb" = ask-parent ]; then verb=ask_parent; fi
"$verb" "$@"
