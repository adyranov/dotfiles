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
  role=""
  harness=""
  model=""
  effort=""
  base=""
  branch=""
  title=""
  prompt_file=""
  schema_file=""
  while [ $# -gt 0 ]; do
    case $1 in
    --role)
      role=$2
      shift 2
      ;;
    --harness)
      harness=$2
      shift 2
      ;;
    --model)
      model=$2
      shift 2
      ;;
    --effort)
      effort=$2
      shift 2
      ;;
    --base)
      base=$2
      shift 2
      ;;
    --branch)
      branch=$2
      shift 2
      ;;
    --title)
      title=$2
      shift 2
      ;;
    --prompt-file)
      prompt_file=$2
      shift 2
      ;;
    --schema-file)
      schema_file=$2
      shift 2
      ;;
    *)
      printf 'paseo: unknown spawn option %s\n' "$1" >&2
      return 2
      ;;
    esac
  done
  [ -n "$prompt_file" ] || {
    printf 'paseo: spawn needs at least --prompt-file\n' >&2
    return 2
  }
  [ -f "$prompt_file" ] || {
    printf 'paseo: no prompt file at %s\n' "$prompt_file" >&2
    return 2
  }
  # An agy thread runs agy's default model: it takes neither model nor effort.
  [ "$harness" = agy ] && {
    model=""
    effort=""
  }
  # A bare branch resolves remote-first; the local integration HEAD is the base.
  # A ref or an object id (the gated sha) passes through unchanged.
  if [ -n "$base" ]; then
    case $base in
    refs/*) base_ref=$base ;;
    *) if printf '%s' "$base" | grep -Eqx '[0-9a-f]{7,40}'; then base_ref=$base; else base_ref=refs/heads/$base; fi ;;
    esac
  fi

  set -- run --no-wait -q
  [ -z "$title" ] || set -- "$@" --title "$title"
  [ -z "$harness" ] || set -- "$@" --provider "$harness"
  [ -z "$model" ] || set -- "$@" --model "$model"
  [ -z "$effort" ] || set -- "$@" --thinking "$effort"
  [ -z "$role" ] || set -- "$@" --label "role=$role"
  set -- "$@" --env "SHIP_APP=paseo"
  # The orchestrator's own agent id is this thread's parent: forwarding it is
  # what makes the thread's ask-parent reach back.
  [ -z "${PASEO_AGENT_ID:-}" ] || set -- "$@" --env "PASEO_PARENT_ID=$PASEO_AGENT_ID"
  [ -z "${SHIP_RUN_ID:-}" ] || set -- "$@" --label "ship-run=$SHIP_RUN_ID"
  if [ -n "$branch" ]; then
    set -- "$@" --new-workspace worktree --worktree-mode branch-off \
      --new-branch "$branch"
  elif [ -n "$base" ]; then
    # A read-only role takes no branch of its own. Paseo has no detached mode,
    # and checkout-branch on the ticket branch collides with the worker's
    # checkout of it, which git refuses: branch off the base onto a throwaway,
    # unique per spawn so two readers of one base never collide. Its name goes
    # to stderr: `ship-app delete --branch <it> --base <base>` removes it.
    [ -n "$role" ] || {
      printf 'paseo: spawn with a base and no branch needs --role to name it\n' >&2
      return 2
    }
    # The run id reaches a ref name: anything git refuses becomes "-", and
    # runs of dots squeeze to one, since ".." is no valid ref either.
    run_id=$(printf '%s' "${SHIP_RUN_ID:-$(date +%Y%m%d%H%M%S)}" | tr -c 'A-Za-z0-9._-' '-' | tr -s .)
    throwaway="ship-ro/$role-$run_id-$$"
    printf 'paseo: read-only throwaway branch %s at %s\n' "$throwaway" "$base" >&2
    set -- "$@" --new-workspace worktree --worktree-mode branch-off \
      --new-branch "$throwaway"
  fi
  [ -z "$base" ] || set -- "$@" --base "$base_ref"
  [ -z "$schema_file" ] || set -- "$@" --output-schema "$schema_file"
  set -- "$@" "$(cat "$prompt_file")"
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
  # inspect carries no model field on every release seen so far: the log names it.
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
  "$PASEO_BIN" logs "$1" --tail 200
}

stop() {
  "$PASEO_BIN" stop "$1"
}

delete() {
  "$PASEO_BIN" delete "$1"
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
  printf 'usage: paseo.sh <detect|spawn|model|wait|output|stop|delete|ask-parent> ...\n' >&2
  exit 2
}
shift
if [ "$verb" = ask-parent ]; then verb=ask_parent; fi
"$verb" "$@"
