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
      printf 'bb: unknown spawn option %s\n' "$1" >&2
      return 2
      ;;
    esac
  done
  [ -n "$harness" ] && [ -n "$prompt_file" ] && [ -n "$branch" ] && [ -n "$base" ] || {
    printf 'bb: spawn needs at least --harness, --base, --branch and --prompt-file\n' >&2
    return 2
  }
  [ -f "$prompt_file" ] || {
    printf 'bb: no prompt file at %s\n' "$prompt_file" >&2
    return 2
  }
  # An agy thread runs agy's default model: it takes neither model nor effort.
  [ "$harness" = agy ] && {
    model=""
    effort=""
  }
  # A bare branch resolves remote-first; the local integration HEAD is the base.
  case $base in refs/*) base_ref=$base ;; *) base_ref=refs/heads/$base ;; esac

  prompt=$prompt_file
  if [ -n "$schema_file" ]; then
    # bb has no native output schema: the schema rides in the prompt, and the
    # reply is asked for as exactly that JSON.
    tmp=$(mktemp)
    cat "$prompt_file" >"$tmp"
    printf '\n\nReply with exactly this JSON and nothing else:\n%s\n' \
      "$(cat "$schema_file")" >>"$tmp"
    trap 'rm -f "$tmp"' EXIT
    prompt=$tmp
  fi

  # bb's provider ids are not the harness names: agy is acp-antigravity and
  # claude is claude-code; pi and codex share their names. `bb provider list`
  # is the source of truth.
  case $harness in
  agy) provider=acp-antigravity ;;
  claude) provider=claude-code ;;
  pi | codex) provider=$harness ;;
  *)
    printf 'bb: unknown harness %s (expected agy, claude, pi or codex)\n' "$harness" >&2
    return 2
    ;;
  esac
  set -- thread spawn --json --title "$title" --prompt-file "$prompt" \
    --environment-provider git-worktree \
    --environment-inputs "$(jq -cn --arg b "$branch" \
      '{branch:{kind:"named",name:$b}}')" \
    --base-branch "$base_ref" --provider "$provider"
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

verb=${1:-}
[ -n "$verb" ] || {
  printf 'usage: bb.sh <detect|spawn|model|wait|output|stop|delete> ...\n' >&2
  exit 2
}
shift
"$verb" "$@"
