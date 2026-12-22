#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The ship-app verbs the v3 engine keeps after the review: the archive verb,
# the zero-worktree read-only spawns, and the final-assistant-text extraction.
# Everything runs from the source tree, like the other suites.

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_DISPATCHER="$SHIP_DIR/exact_scripts/executable_ship-app"

# Write a fixture file without a redirect onto a variable path.
ship_write() { printf '%s\n' "$2" | tee "$1" >/dev/null; }

# Stubs for the two control apps, recorded the way tests/ship-skill.bats stubs
# them: every argv lands in $SHIP_STUB_LOG, and each app answers `status` only
# when its SHIP_STUB_*_UP knob is 0. The paseo stub answers `logs` from the
# fixture named by SHIP_STUB_PASEO_LOGS, so the output tests feed it real JSON.
ship_stub_bin() {
  local stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  # The host running the suite may itself be inside a control app session.
  unset SHIP_APP SHIP_RUN_ID PASEO_AGENT_ID BB_PROJECT_ID BB_CLI BB_THREAD_ID SHIP_APP_BIN
  tee "$stub/paseo" <<'STUB' >/dev/null
#!/bin/sh
printf 'paseo %s\n' "$*" >>"$SHIP_STUB_LOG"
case "$1" in
status) exit "${SHIP_STUB_PASEO_UP:-1}" ;;
run) echo pstub-1 ;;
logs) cat "${SHIP_STUB_PASEO_LOGS:-/dev/null}" ;;
archive) echo archived ;;
esac
exit 0
STUB
  tee "$stub/bb" <<'STUB' >/dev/null
#!/bin/sh
printf 'bb %s\n' "$*" >>"$SHIP_STUB_LOG"
case "$1" in
status) exit "${SHIP_STUB_BB_UP:-1}" ;;
thread) echo '{"id":"bstub-1"}' ;;
esac
exit 0
STUB
  chmod +x "$stub/paseo" "$stub/bb"
}

ship_log_has() { grep -qF -e "$1" "$BATS_TEST_TMPDIR/app.log" 2>/dev/null; }

# Run the dispatcher with both apps' daemons down unless a test raises them.
ship_app() {
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" SHIP_STUB_LOG="$BATS_TEST_TMPDIR/app.log" \
    "$SHIP_DISPATCHER" "$@"
}

# The ship-app spawn fixtures: a feature directory carrying one ticket and a
# spec, plus a role-brief directory standing in for ~/.config/agents/roles.
ship_feature() {
  local feature="$BATS_TEST_TMPDIR/$1"
  mkdir -p "$feature/issues"
  ship_write "$feature/issues/03-exa.md" '# 03: Exa everywhere

ticket body line'
  ship_write "$feature/spec.md" '# the spec'
  mkdir -p "$BATS_TEST_TMPDIR/roles"
  ship_write "$BATS_TEST_TMPDIR/roles/worker.md" 'WORKER BRIEF BODY'
  ship_write "$BATS_TEST_TMPDIR/roles/checker.md" 'CHECKER BRIEF BODY'
  ship_write "$BATS_TEST_TMPDIR/roles/reviewer.md" 'REVIEWER BRIEF BODY'
  printf '%s\n%s\n' "$feature/issues/03-exa.md" "$feature/spec.md"
}

@test "the paseo checker and reviewer spawns run in the caller workspace, zero worktrees" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature ro-feature)

  cd "$BATS_TEST_TMPDIR/ro-feature"
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--cwd $BATS_TEST_TMPDIR/ro-feature" \
    || fail "the read-only thread does not run in the caller workspace: $log"
  ! ship_log_has "--new-workspace" || fail "the read-only spawn created a workspace: $log"
  ! ship_log_has "--new-branch" || fail "the read-only spawn created a branch: $log"
  ! ship_log_has "ship-ro" || fail "a throwaway branch survived: $log"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"

  # A reviewer on a gated base runs in the caller workspace the same way.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  ship_app spawn --role reviewer --spec "$spec" --base 0123456789abcdef0123456789abcdef01234567
  [ "$status" -eq 0 ] || fail "the reviewer spawn failed: $output"
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--cwd $BATS_TEST_TMPDIR/ro-feature" \
    || fail "the reviewer does not run in the caller workspace: $log"
  ! ship_log_has "--new-workspace" || fail "the reviewer spawn created a workspace: $log"
  ! ship_log_has "ship-ro" || fail "a throwaway branch survived: $log"

  # A writer still gets its own worktree off the base.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --base refs/heads/ro-feature/03
  [ "$status" -eq 0 ] || fail "the worker spawn failed: $output"
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--new-workspace worktree" || fail "the writer lost its worktree: $log"
  ship_log_has "--new-branch ro-feature/03" || fail "the writer branch is missing: $log"
  ship_log_has "--base refs/heads/ro-feature/03" || fail "the writer base is missing: $log"
}

@test "the bb checker spawn runs in the caller workspace with no worktree and no branch" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1 SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature bb-ro-feature)

  cd "$BATS_TEST_TMPDIR/bb-ro-feature"
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--environment $BATS_TEST_TMPDIR/bb-ro-feature" \
    || fail "the read-only thread does not run in the caller workspace: $log"
  ! ship_log_has "--new-environment" || fail "the read-only spawn created an environment: $log"
  ! ship_log_has "--base-branch" \
    || fail "bb's --base-branch is a new-worktree option and must not ride the read-only spawn: $log"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"

  # A writer still gets the bb worktree environment and its base.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --base refs/heads/bb-ro-feature/03
  [ "$status" -eq 0 ] || fail "the worker spawn failed: $output"
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--new-environment worktree" || fail "the writer lost its worktree: $log"
  ship_log_has "--base-branch refs/heads/bb-ro-feature/03" || fail "the writer base is missing: $log"
}

@test "the paseo output prints only the final assistant text, not the raw log" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  local logs="$BATS_TEST_TMPDIR/paseo-logs.json"
  ship_write "$logs" '{"agentId":"x","items":[
    {"type":"reasoning","text":"hmm, let me look"},
    {"type":"tool_call","name":"bash","detail":{"command":"ls"}},
    {"type":"assistant_message","text":"FINAL TEXT"}]}'
  export SHIP_STUB_PASEO_LOGS="$logs"

  ship_app output pstub-1
  [ "$status" -eq 0 ] || fail "output failed: $output"
  [ "$output" = "FINAL TEXT" ] || fail "the output is not the final assistant text alone: $output"

  # A thread with no final assistant message yet fails instead of dumping logs.
  ship_write "$logs" '{"agentId":"x","items":[{"type":"reasoning","text":"still working"}]}'
  ship_app output pstub-1
  [ "$status" -ne 0 ] || fail "a thread with no final message printed: $output"
  [[ "$output" == *"no final assistant message"* ]] || fail "the refusal names no reason: $output"
}

# A repo with one merged branch sitting in a clean worktree and one dirty
# worktree on its own branch; both worktrees exist for the assertions.
ship_archive_repo() {
  local repo="$BATS_TEST_TMPDIR/archiverepo"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/file.txt" hello
  git -C "$repo" add file.txt
  git -C "$repo" commit -qm base
  git -C "$repo" worktree add -q -b my-feature/04 "$BATS_TEST_TMPDIR/wt-merged"
  ship_write "$BATS_TEST_TMPDIR/wt-merged/w.txt" wip
  git -C "$BATS_TEST_TMPDIR/wt-merged" add w.txt
  git -C "$BATS_TEST_TMPDIR/wt-merged" commit -qm wip
  git -C "$repo" merge -q --no-ff my-feature/04 -m "merge 04" || fail "the fixture merge failed"
  git -C "$repo" worktree add -q -b my-feature/05 "$BATS_TEST_TMPDIR/wt-dirty"
  ship_write "$BATS_TEST_TMPDIR/wt-dirty/d.txt" uncommitted work
  printf '%s\n' "$repo"
}

# bats test_tags=slow
@test "ship-app archive soft-deletes the thread and removes only the clean merged worktree" {
  ship_stub_bin
  local repo
  repo="$(ship_archive_repo)"
  cd "$repo"

  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  ship_app archive pstub-9 --worktree "$BATS_TEST_TMPDIR/wt-merged" \
    --branch my-feature/04 --base main
  [ "$status" -eq 0 ] || fail "the archive failed: $output"
  ship_log_has "paseo archive pstub-9" || fail "the thread was not archived: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ ! -e "$BATS_TEST_TMPDIR/wt-merged" ] || fail "the merged worktree survived the archive"
  ! git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/04 \
    || fail "the merged branch survived the archive"

  # The dirty worktree keeps thread, worktree and branch, and the adapter is
  # never called for it.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  ship_app archive bstub-9 --worktree "$BATS_TEST_TMPDIR/wt-dirty" \
    --branch my-feature/05 --base main
  [ "$status" -ne 0 ] || fail "archive exited 0 over a dirty worktree: $output"
  [[ "$output" == *"kept"* ]] || fail "the report does not say the worktree was kept: $output"
  ! ship_log_has "thread archive" || fail "the adapter was called for a dirty worktree: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -f "$BATS_TEST_TMPDIR/wt-dirty/d.txt" ] || fail "the uncommitted work was discarded"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/05 \
    || fail "the branch did not survive the kept worktree"

  # The bb adapter archives through bb thread archive.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  ship_app archive bstub-9 --worktree "$BATS_TEST_TMPDIR/wt-dirty"
  [ "$status" -ne 0 ] || fail "archive exited 0 with no worktree to check: $output"
  ! ship_log_has "thread archive" || fail "the adapter was called unchecked: $(cat "$BATS_TEST_TMPDIR/app.log")"
}
