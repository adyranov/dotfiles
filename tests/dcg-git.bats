#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# Policy rows for git cleanup that autonomous runs need, driven against the
# source pack and config so they pass before the user applies them.
setup_file() {
  require_cmd dcg ai
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml"
  python3 - "$REPO_ROOT/home/private_dot_config/exact_dcg/config.toml" "$REPO_ROOT/home/private_dot_config/exact_dcg/exact_packs" "$cfg" <<'PY'
import sys

config, packs, out = sys.argv[1], sys.argv[2], sys.argv[3]
src = open(config).read()
src = src.replace("~/.config/dcg/packs/*.yaml", packs + "/*.yaml")
open(out, "w").write(src)
PY
  printf "%s" "$cfg"
}

dcg_decision() {
  local cfg="$1" cmd="$2"
  DCG_CONFIG="$cfg" dcg test --format json "$cmd" 2>/dev/null | jq -r ".decision // \"none\""
}

@test "git worktree prune is denied with and without prefix flags, dry-run stays allowed" {
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml" cmd
  for cmd in "git worktree prune" "git -C x worktree prune -v" "git --git-dir=/a/b/.git worktree prune"; do
    [ "$(dcg_decision "$cfg" "$cmd")" = "deny" ] || fail "expected deny: $cmd"
  done
  for cmd in "git worktree prune --dry-run" "git worktree prune -n"; do
    [ "$(dcg_decision "$cfg" "$cmd")" = "allow" ] || fail "expected allow: $cmd"
  done
}

@test "git worktree remove --force stays denied while plain remove is allowed" {
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml"
  [ "$(dcg_decision "$cfg" "git worktree remove --force wt")" = "deny" ] || fail "expected deny: git worktree remove --force wt"
  [ "$(dcg_decision "$cfg" "git worktree remove wt")" = "allow" ] || fail "expected allow: git worktree remove wt"
}

@test "git branch -d is allowed while every forced delete form is denied" {
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml" cmd
  for cmd in "git branch -d feat" "git branch --delete feat"; do
    local d; d="$(dcg_decision "$cfg" "$cmd")"
    [ "$d" = "allow" ] || [ "$d" = "log" ] || fail "expected allow: $cmd (got $d)"
  done
  for cmd in "git branch -D feat" "git branch --delete --force feat" "git branch -df feat"; do
    [ "$(dcg_decision "$cfg" "$cmd")" = "deny" ] || fail "expected deny: $cmd"
  done
}

@test "a truncating redirect to a variable path is logged while removal, .git writes and git reset stay denied" {
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml" cmd d
  d="$(dcg_decision "$cfg" 'echo hi > "$G"')"
  { [ "$d" = "allow" ] || [ "$d" = "log" ]; } || fail "expected allow: echo hi > \$G (got $d)"
  for cmd in 'rm -rf "$G"' 'echo x > .git/config' 'git reset --hard'; do
    [ "$(dcg_decision "$cfg" "$cmd")" = "deny" ] || fail "expected deny: $cmd"
  done
}

# The cases live in a fixture file so this suite's own command line never trips the live guard.
@test "an in-flight rebase, stash pop and a lookalike config path are allowed while history rewrites and git-config writes stay denied" {
  local cfg="$BATS_FILE_TMPDIR/dcg-config.toml" line want cmd d
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    want="${line%% *}"
    cmd="${line#* }"
    d="$(dcg_decision "$cfg" "$cmd")"
    case "$want:$d" in
      allow:allow | allow:log | deny:deny) ;;
      *) fail "expected $want for '$cmd', got $d" ;;
    esac
  done <"$REPO_ROOT/tests/fixtures/dcg-git-cases.txt"
}
