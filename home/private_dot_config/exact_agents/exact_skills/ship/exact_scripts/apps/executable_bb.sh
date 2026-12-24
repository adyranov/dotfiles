#!/usr/bin/env sh
# The bb adapter for the ship-app contract (../../references/app-contract.md).
# Needs jq: every bb verb that answers machine-readably is read as JSON here.
set -eu

# shellcheck disable=SC1007
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# config.env is the one rendered file; env vars win over it, it wins over the
# built-in defaults below.
# shellcheck source=/dev/null
[ -f "$here/../../config.env" ] && . "$here/../../config.env"

BB_BIN=${BB_BIN:-bb}

detect() {
  if "$BB_BIN" status >/dev/null 2>&1; then
    return 0
  fi
  printf "bb: no daemon answers; start it with the server-start command bb --help names\n" >&2
  return 1
}

spawn() {
  # bb refuses the spawn without a project, and the parent wiring needs a
  # thread to parent to: neither can be guessed outside a bb thread.
  [ -n "${BB_PROJECT_ID:-}" ] || {
    printf 'bb: BB_PROJECT_ID is unset: run ship from a bb thread, or set BB_PROJECT_ID\n' >&2
    return 1
  }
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

  prompt=$prompt_file
  if [ -n "$branch" ] || [ -n "$schema_file" ]; then
    tmp=$(mktemp)
    cat "$prompt_file" >"$tmp"
    # bb's --new-environment worktree names its branch itself, so the named
    # branch reaches the thread as an instruction to switch before editing.
    if [ -n "$branch" ]; then
      printf '\n\nBefore any edit, run git switch -c %s in this worktree: the worktree branch is named by bb, so the branch arrives as this instruction.\n' \
        "$branch" >>"$tmp"
    fi
    if [ -n "$schema_file" ]; then
      # bb has no native output schema: the schema rides in the prompt, and the
      # reply is asked for as exactly that JSON.
      printf '\n\nReply with exactly this JSON and nothing else:\n%s\n' \
        "$(cat "$schema_file")" >>"$tmp"
    fi
    trap 'rm -f "$tmp"' EXIT
    prompt=$tmp
  fi

  # bb's provider ids are not the harness names: agy is acp-antigravity and
  # claude is claude-code; pi and codex share their names. `bb provider list`
  # is the source of truth. No --harness means no --provider: bb remembers the
  # project's own provider choice.
  provider=""
  if [ -n "$harness" ]; then
    case $harness in
    agy) provider=acp-antigravity ;;
    claude) provider=claude-code ;;
    pi | codex) provider=$harness ;;
    *)
      printf 'bb: unknown harness %s (expected agy, claude, pi or codex)\n' "$harness" >&2
      return 2
      ;;
    esac
  fi
  # The writer answers at full permissions, so it is not stopped on approvals;
  # bb has no read-only mode (accept-edits|auto|full), so the read-only roles
  # get auto. The parent wiring rides only when this session is itself a bb
  # thread, for there is no parent to reach outside one. A writer thread gets
  # a fresh worktree; a read-only role (checker, reviewer) takes none: it runs
  # in the caller's workspace and reads the diffs with git diff / git show
  # against the ref the spawn names. bb's --base-branch is a new-worktree
  # option, so it rides only the writer.
  set -- thread spawn --json --prompt-file "$prompt"
  case $role in
  checker | reviewer)
    set -- "$@" --environment "$PWD" --permission-mode auto
    ;;
  *)
    set -- "$@" --new-environment worktree --permission-mode full
    [ -z "$base_ref" ] || set -- "$@" --base-branch "$base_ref"
    ;;
  esac
  set -- "$@" --project "$BB_PROJECT_ID"
  [ -z "${BB_THREAD_ID:-}" ] ||
    set -- "$@" --parent-self --parent-notifications auto
  [ -z "$title" ] || set -- "$@" --title "$title"
  [ -z "$provider" ] || set -- "$@" --provider "$provider"
  [ -z "$model" ] || set -- "$@" --model "$model"
  [ -z "$effort" ] || set -- "$@" --reasoning-level "$effort"
  "$BB_BIN" "$@" | jq -er '.id'
}

model() {
  id=$1
  m=$("$BB_BIN" thread show --json "$id" | jq -r '.executionOptions.model // empty')
  [ -n "$m" ] || {
    printf 'bb: thread %s reports no model\n' "$id" >&2
    return 1
  }
  printf '%s\n' "$m"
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
    "$BB_BIN" thread wait "$id" --timeout "$timeout"
  else
    "$BB_BIN" thread wait "$id"
  fi
}

output() {
  "$BB_BIN" thread output --json "$1" | jq -er '.output'
}

stop() {
  "$BB_BIN" thread stop "$1"
}

delete() {
  "$BB_BIN" thread delete "$1" --yes
}

archive() {
  "$BB_BIN" thread archive "$1"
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
      printf 'bb: unknown ask-parent option %s\n' "$1" >&2
      return 2
      ;;
    esac
  done
  [ -n "$message_file" ] && [ -f "$message_file" ] || {
    printf 'bb: ask-parent needs an existing --message-file\n' >&2
    return 2
  }
  # bb status names this thread's parent; a thread with no parent has no one
  # to ask, and that is a failure, never a silent no-op.
  parent=$("$BB_BIN" status --json 2>/dev/null | jq -r '.thread.parentThreadId // empty' 2>/dev/null) || parent=""
  [ -n "$parent" ] || {
    printf 'bb: this thread has no parent to ask: bb status reports no parentThreadId\n' >&2
    return 1
  }
  "$BB_BIN" thread tell "$parent" --message-file "$message_file"
}

verb=${1:-}
[ -n "$verb" ] || {
  printf 'usage: bb.sh <detect|spawn|model|wait|output|stop|delete|archive|ask-parent> ...\n' >&2
  exit 2
}
shift
if [ "$verb" = ask-parent ]; then verb=ask_parent; fi
"$verb" "$@"
