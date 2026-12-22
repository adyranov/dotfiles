#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The ship v3 core: the crash-resumable Run Ledger (ship-state), the orphan
# Thread/worktree reaper (ship-reap), the archive verb, and the zero-worktree
# read-only spawns. Everything runs from the source tree, like the other suites.

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_SCRIPTS="$SHIP_DIR/exact_scripts"
SHIP_DISPATCHER="$SHIP_SCRIPTS/executable_ship-app"
SHIP_STATE="$SHIP_SCRIPTS/executable_ship-state"
SHIP_REAP="$SHIP_SCRIPTS/executable_ship-reap"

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

# A repo whose issues dir feeds `ship-state init`; prints the repo path and
# writes the preflight JSON beside it.
ship_ledger_repo() {
  local repo="$BATS_TEST_TMPDIR/ledgerrepo"
  mkdir -p "$repo/issues"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/AGENTS.md" '# Repo

Gate: mise run check'
  ship_write "$repo/issues/01-a.md" '# 01: A

Blocked by: None (can start immediately)

- [ ] one'
  ship_write "$repo/issues/02-b.md" '# 02: B

Blocked by: 01

- [ ] two'
  ship_write "$repo/issues/03-c.md" '# 03: C

Blocked by: 02

- [ ] three'
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  jq -n --arg root "$repo" \
    '{feature: "my-feature", root: $root, spec: ($root + "/spec.md"),
      tickets_glob: ($root + "/issues/*.md"), base: "main",
      gate: "mise run check", branch: "feat/my-feature",
      tickets: ["01", "02", "03"]}' >"$BATS_TEST_TMPDIR/preflight.json"
  printf '%s\n' "$repo"
}

ship_ledger() { printf '%s\n' "$(git -C "$1" rev-parse --absolute-git-dir)/ship-runs/r1.json"; }

@test "ship-state init builds the ledger and show prints the wave and the next ready actions" {
  local repo
  repo="$(ship_ledger_repo)"
  cd "$repo"

  run "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json"
  [ "$status" -eq 0 ] || fail "init failed: $output"
  local ledger
  ledger="$(ship_ledger "$repo")"
  [ -f "$ledger" ] || fail "no ledger at $ledger"
  [ "$(jq -r .status "$ledger")" = "running" ] || fail "the run is not running: $output"
  [ "$(jq -r '.tickets[0].status' "$ledger")" = "pending" ] || fail "ticket 01 is not pending"
  [ "$(jq -r '.tickets[1].blocked_by[0]' "$ledger")" = "01" ] ||
    fail "ticket 02 does not record its dependency on 01"

  run "$SHIP_STATE" show r1
  [ "$status" -eq 0 ] || fail "show failed: $output"
  grep -qx "next: 01" <<<"$output" || fail "the next ready action is not 01: $output"
  grep -qx "  02 pending (blocked by 01)" <<<"$output" ||
    fail "the wave does not show 02 waiting on 01: $output"

  # A second init refuses to clobber the run; --force replaces it.
  run "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json"
  [ "$status" -ne 0 ] || fail "init clobbered an existing ledger: $output"
  [[ "$output" == *"--force"* ]] || fail "the refusal does not name --force: $output"
  run "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json" --force
  [ "$status" -eq 0 ] || fail "init --force failed: $output"
}

@test "ship-state records ticket and stage transitions, and finish closes the run" {
  local repo
  repo="$(ship_ledger_repo)"
  cd "$repo"
  local ledger
  "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json" >/dev/null
  ledger="$(ship_ledger "$repo")"

  "$SHIP_STATE" set-ticket r1 01 --status running --thread t-1 \
    --branch my-feature/01 --worktree "$BATS_TEST_TMPDIR/wt01" --attempts 1
  [ "$(jq -r '.tickets[0] | .status + " " + .thread + " " + .branch + " " + (.attempts | tostring)' "$ledger")" \
    = "running t-1 my-feature/01 1" ] || fail "the ticket transition was not recorded: $(jq -c '.tickets[0]' "$ledger")"
  [ "$(jq -r '.tickets[0].worktree' "$ledger")" = "$BATS_TEST_TMPDIR/wt01" ] ||
    fail "the worktree was not recorded"

  "$SHIP_STATE" set-stage r1 --gate-sha 0123456789abcdef0123456789abcdef01234567 \
    --gate-exit 0 --reviewer-verdict pass --pr-url https://example.invalid/pr/1
  [ "$(jq -r '.stages.gate_sha' "$ledger")" = "0123456789abcdef0123456789abcdef01234567" ] ||
    fail "the gate sha was not recorded"
  [ "$(jq -r '.stages.gate_exit' "$ledger")" = "0" ] || fail "the gate exit was not recorded"
  [ "$(jq -r '.stages.reviewer_verdict' "$ledger")" = "pass" ] || fail "the verdict was not recorded"
  [ "$(jq -r '.stages.pr_url' "$ledger")" = "https://example.invalid/pr/1" ] ||
    fail "the PR url was not recorded"

  # With 01 merged, 02 becomes the next ready action.
  "$SHIP_STATE" set-ticket r1 01 --status merged
  run "$SHIP_STATE" show r1
  [ "$status" -eq 0 ] || fail "show failed: $output"
  grep -qx "next: 02" <<<"$output" || fail "02 did not become ready after 01 merged: $output"

  "$SHIP_STATE" finish r1
  [ "$(jq -r .status "$ledger")" = "finished" ] || fail "finish did not close the run"

  # A bad status, an unknown ticket and a non-numeric attempt count are refused.
  run "$SHIP_STATE" set-ticket r1 02 --status bogus
  [ "$status" -ne 0 ] || fail "a bogus status was accepted: $output"
  run "$SHIP_STATE" set-ticket r1 99 --status pending
  [ "$status" -ne 0 ] || fail "an unknown ticket was accepted: $output"
  run "$SHIP_STATE" set-ticket r1 02 --attempts x
  [ "$status" -ne 0 ] || fail "a non-numeric attempt count was accepted: $output"
  run "$SHIP_STATE" set-stage r1 --reviewer-verdict maybe
  [ "$status" -ne 0 ] || fail "a bogus verdict was accepted: $output"
}

@test "ship-state resumes a run after a simulated crash and ignores a stale temp file" {
  local repo
  repo="$(ship_ledger_repo)"
  cd "$repo"
  local ledger gitdir
  "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json" >/dev/null
  ledger="$(ship_ledger "$repo")"
  gitdir="$(git -C "$repo" rev-parse --absolute-git-dir)"

  # The run dies mid-wave: 01 is running and nothing else is recorded.
  "$SHIP_STATE" set-ticket r1 01 --status running --thread t-1 --attempts 1
  # A crash between the temp write and the rename leaves a stale temp file
  # beside the ledger; the ledger itself is never half-written.
  ship_write "$gitdir/ship-runs/.r1.json.tmp.4242" 'partial json'

  run "$SHIP_STATE" show r1
  [ "$status" -eq 0 ] || fail "show failed after the crash: $output"
  jq -e . "$ledger" >/dev/null || fail "the ledger is not valid JSON after the crash"
  [ "$(jq -r '.tickets[0].status' "$ledger")" = "running" ] ||
    fail "the mid-wave state was lost: $(jq -c '.tickets[0]' "$ledger")"
  grep -qx "  01 running thread=t-1 attempts=1" <<<"$output" ||
    fail "the resume does not show the running ticket: $output"
  grep -qx "next: (none)" <<<"$output" || fail "02 is not waiting on 01: $output"

  # The wave continues where it stopped.
  "$SHIP_STATE" set-ticket r1 01 --status merged
  run "$SHIP_STATE" resume r1
  [ "$status" -eq 0 ] || fail "resume failed: $output"
  grep -qx "next: 02" <<<"$output" || fail "the resumed run does not offer 02: $output"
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

# bats test_tags=slow
@test "ship-reap archives orphaned threads and safe worktrees, and --purge hard-deletes" {
  ship_stub_bin
  local repo
  repo="$(ship_ledger_repo)"
  cd "$repo"
  local ledger
  "$SHIP_STATE" init r1 --preflight "$BATS_TEST_TMPDIR/preflight.json" >/dev/null
  ledger="$(ship_ledger "$repo")"

  # Ticket 01 merged cleanly and its thread was already archived; ticket 02
  # is running with a clean worktree on a branch merged into main, and ticket
  # 03 is running with a dirty worktree.
  git -C "$repo" worktree add -q -b my-feature/02 "$BATS_TEST_TMPDIR/wt-02"
  ship_write "$BATS_TEST_TMPDIR/wt-02/w.txt" wip
  git -C "$BATS_TEST_TMPDIR/wt-02" add w.txt
  git -C "$BATS_TEST_TMPDIR/wt-02" commit -qm wip
  git -C "$repo" merge -q --no-ff my-feature/02 -m "merge 02" || fail "the fixture merge failed"
  git -C "$repo" worktree add -q -b my-feature/03 "$BATS_TEST_TMPDIR/wt-03"
  ship_write "$BATS_TEST_TMPDIR/wt-03/d.txt" uncommitted work
  "$SHIP_STATE" set-ticket r1 01 --status merged --thread t-1
  "$SHIP_STATE" set-ticket r1 02 --status running --thread t-2 \
    --branch my-feature/02 --worktree "$BATS_TEST_TMPDIR/wt-02"
  "$SHIP_STATE" set-ticket r1 03 --status running --thread t-3 \
    --branch my-feature/03 --worktree "$BATS_TEST_TMPDIR/wt-03"

  # A mock ship-app records every call instead of touching a daemon.
  ship_write "$BATS_TEST_TMPDIR/bin/ship-app" '#!/bin/sh
printf "ship-app %s\n" "$*" >>"$SHIP_STUB_LOG"
exit 0'
  chmod +x "$BATS_TEST_TMPDIR/bin/ship-app"
  export SHIP_APP_BIN="$BATS_TEST_TMPDIR/bin/ship-app" SHIP_STUB_LOG="$BATS_TEST_TMPDIR/app.log"

  run "$SHIP_REAP" --run r1
  [ "$status" -eq 0 ] || fail "the reap failed: $output"
  ship_log_has "ship-app stop t-2" || fail "the orphaned thread was not stopped: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "ship-app archive t-2" || fail "the orphaned thread was not archived: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "ship-app archive t-3" || fail "the blocked thread was not archived: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "ship-app archive t-1" || fail "a merged ticket's thread was reaped: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ ! -e "$BATS_TEST_TMPDIR/wt-02" ] || fail "the clean merged worktree survived the reap"
  ! git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/02 \
    || fail "the merged branch survived the reap"
  [ -f "$BATS_TEST_TMPDIR/wt-03/d.txt" ] || fail "the dirty worktree was destroyed without --force"

  # --purge hard-deletes the threads instead of archiving them.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  run "$SHIP_REAP" --run r1 --purge
  [ "$status" -eq 0 ] || fail "the purge failed: $output"
  ship_log_has "ship-app delete t-2" || fail "--purge did not hard-delete: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "ship-app delete t-3" || fail "--purge did not hard-delete t-3: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "ship-app archive" || fail "--purge still archived: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # --force removes the dirty worktree even without a merge.
  rm -f "$BATS_TEST_TMPDIR/app.log"
  run "$SHIP_REAP" --run r1 --force
  [ "$status" -eq 0 ] || fail "the forced reap failed: $output"
  [ ! -e "$BATS_TEST_TMPDIR/wt-03" ] || fail "--force did not remove the dirty worktree"

  # A finished run is stale-free: --all skips it and reaps nothing.
  "$SHIP_STATE" finish r1
  rm -f "$BATS_TEST_TMPDIR/app.log"
  run "$SHIP_REAP" --all
  [ "$status" -eq 0 ] || fail "the --all reap failed: $output"
  [ ! -s "$BATS_TEST_TMPDIR/app.log" ] ||
    fail "a finished run was reaped: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [[ "$output" == *"no unfinished run ledgers"* ]] || fail "the empty reap reports nothing: $output"
}
