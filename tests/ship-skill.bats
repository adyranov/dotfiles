#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The ship-gate stdout test uses `run --separate-stderr`; without this bats emits BW02.
bats_require_minimum_version 1.5.0

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_DISPATCHER="$SHIP_DIR/exact_scripts/executable_ship-app"

# Stubs for the two control apps, recorded the way tests/ai.bats stubs nono:
# every argv lands in $SHIP_STUB_LOG, and each app answers `status` only when
# its SHIP_STUB_*_UP knob is 0, so a test decides which daemons are live.
# Files arrive through tee: the guard refuses a redirected truncate onto a
# variable path, which is exactly what a stub fixture looks like from outside.
ship_stub_bin() {
  local stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  # The host running the suite may itself be inside a control app session.
  unset SHIP_APP SHIP_RUN_ID PASEO_AGENT_ID BB_PROJECT_ID BB_CLI BB_THREAD_ID
  tee "$stub/paseo" <<'STUB' >/dev/null
#!/bin/sh
printf 'paseo %s\n' "$*" >>"$SHIP_STUB_LOG"
case "$1" in
status) exit "${SHIP_STUB_PASEO_UP:-1}" ;;
run) echo pstub-1 ;;
logs) cat "${SHIP_STUB_PASEO_LOGS:-/dev/null}" ;;
inspect) echo '{}' ;;
ls) cat "${SHIP_STUB_PASEO_AGENTS:-/dev/null}" ;;
workspace)
  case $2 in
  ls) cat "${SHIP_STUB_PASEO_WORKSPACES:-/dev/null}" ;;
  archive) mkdir -p "$BATS_TEST_TMPDIR/paseo-stub" && touch "$BATS_TEST_TMPDIR/paseo-stub/$2" ;;
  esac
  ;;
archive)
  # Live paseo archives a workspace's threads with the workspace, so a later
  # archive of such a thread fails as already archived.
  wsid=$(jq -r --arg id "$2" '[.[] | select(.id == $id)][0].workspaceId // empty' \
    "${SHIP_STUB_PASEO_AGENTS:-/dev/null}" 2>/dev/null) || wsid=""
  if [ -n "$wsid" ] && [ -f "$BATS_TEST_TMPDIR/paseo-stub/$wsid" ]; then
    echo "Error: Agent $2 is already archived" >&2
    exit 1
  fi
  ;;
wait)
  d=${SHIP_STUB_WAIT_DIR:-}
  if [ -n "$d" ] && [ -f "$d/$2" ]; then
    read -r delay st <"$d/$2"
    if [ "$delay" != 0 ]; then
      echo "$$" >>"$SHIP_STUB_WAIT_PIDS"
      exec sleep "$delay"
    fi
    exit "$st"
  fi
  ;;
esac
exit 0
STUB
  tee "$stub/bb" <<'STUB' >/dev/null
#!/bin/sh
printf 'bb %s\n' "$*" >>"$SHIP_STUB_LOG"
prev=""
for a in "$@"; do
  if [ "$prev" = "--prompt-file" ]; then printf 'prompt-content: %s\n' "$(cat "$a")" >>"$SHIP_STUB_LOG"; fi
  prev=$a
done
case "$1" in
status)
  if [ "$2" = "--json" ]; then printf '{"thread":{"parentThreadId":"%s"}}\n' "${SHIP_STUB_BB_PARENT:-}"; fi
  exit "${SHIP_STUB_BB_UP:-1}"
  ;;
thread)
  case "$2" in
  spawn) echo '{"id":"bstub-1"}' ;;
  show) echo '{"executionOptions":{"model":"bb-model-9"}}' ;;
  output) echo '{"output":"final text"}' ;;
  esac
  ;;
esac
exit 0
STUB
  chmod +x "$stub/paseo" "$stub/bb"
}

# Clear the recorded argv log between assertions in one test.
ship_clear_log() { rm -f "$BATS_TEST_TMPDIR/app.log"; }

# Write a fixture file without a redirect onto a variable path.
ship_write() { printf '%s\n' "$2" | tee "$1" >/dev/null; }

# Run the dispatcher with both apps' daemons down unless a test raises them,
# and with none of the app markers this host's own session may carry.
ship_app() {
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" SHIP_STUB_LOG="$BATS_TEST_TMPDIR/app.log" \
    "$SHIP_DISPATCHER" "$@"
}

ship_log_has() { grep -qF -e "$1" "$BATS_TEST_TMPDIR/app.log" 2>/dev/null; }

# bats test_tags=slow
@test "ship-app picks the app the session marker names, and SHIP_APP over both markers" {
  ship_stub_bin
  export SHIP_STUB_PASEO_UP=0 SHIP_STUB_BB_UP=0

  # Both daemons answer, so only the marker can pick.
  export PASEO_AGENT_ID=agent-1
  ship_app detect
  [ "$status" -eq 0 ] || fail "paseo marker failed: $output"
  ship_log_has 'paseo status' || fail "paseo was not driven: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has 'bb status' || fail "the paseo marker drove bb too: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  unset PASEO_AGENT_ID
  export BB_PROJECT_ID=proj-1
  ship_app detect
  [ "$status" -eq 0 ] || fail "bb marker failed: $output"
  ship_log_has 'bb status' || fail "bb was not driven: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  unset BB_PROJECT_ID
  export BB_CLI=/usr/bin/bb
  ship_app detect
  [ "$status" -eq 0 ] || fail "BB_CLI failed: $output"
  ship_log_has 'bb status' || fail "BB_CLI did not pick bb: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # SHIP_APP wins over any marker.
  ship_clear_log
  unset BB_CLI
  export SHIP_APP=paseo PASEO_AGENT_ID=agent-1 BB_PROJECT_ID=proj-1
  ship_app detect
  [ "$status" -eq 0 ] || fail "SHIP_APP failed: $output"
  ship_log_has 'paseo status' || fail "SHIP_APP=paseo did not drive paseo"
}

@test "two live daemons and no marker refuse, naming both apps; SHIP_APP breaks the tie" {
  ship_stub_bin
  export SHIP_STUB_PASEO_UP=0 SHIP_STUB_BB_UP=0

  ship_app detect
  [ "$status" -ne 0 ] || fail "two answering daemons with no marker were guessed: $output"
  [[ "$output" == *paseo* ]] || fail "the refusal does not name paseo: $output"
  [[ "$output" == *bb* ]] || fail "the refusal does not name bb: $output"
  [[ "$output" == *SHIP_APP* ]] || fail "the refusal does not name SHIP_APP: $output"

  ship_clear_log
  export SHIP_APP=bb
  ship_app detect
  [ "$status" -eq 0 ] || fail "SHIP_APP did not break the tie: $output"
  ship_log_has 'bb status' || fail "SHIP_APP=bb did not pick bb: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "no live daemon refuses and prints each app's start command" {
  ship_stub_bin

  ship_app detect
  [ "$status" -ne 0 ] || fail "no answering daemon exited 0: $output"
  [[ "$output" == *"paseo daemon start"* ]] || fail "the refusal does not print Paseo's start command: $output"
  [[ "$output" == *"bb --help"* ]] || fail "the refusal does not print bb's start command: $output"
}

@test "the paseo adapter passes harness, model, effort, base, branch and title, and folds the schema into the prompt" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt" schema="$BATS_TEST_TMPDIR/schema.json"
  ship_write "$prompt" 'brief and ticket'
  ship_write "$schema" '{"type":"object"}'

  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 SHIP_RUN_ID=run-7
  ship_app spawn --role worker --harness pi --model home-ai/coder --effort high \
    --base feat/x --branch ship/03 --title ship-03 --prompt-file "$prompt" --schema-file "$schema"
  [ "$status" -eq 0 ] || fail "spawn failed: $output"
  [ "$output" = "pstub-1" ] || fail "spawn did not print the thread id: $output"
  ship_log_has 'paseo run --no-wait -q --title ship-03 --provider pi' \
    || fail "the start command is not the agreed form: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--model home-ai/coder" || fail "the model was not passed"
  ship_log_has "--thinking high" || fail "the effort was not passed"
  ship_log_has "--base refs/heads/feat/x" || fail "the base was not passed"
  ship_log_has "--new-branch ship/03" || fail "the branch was not passed"
  ship_log_has "--env SHIP_APP=paseo" || fail "the thread does not carry SHIP_APP"
  ship_log_has "--label ship-run=run-7" || fail "the run label is missing"
  ship_log_has "brief and ticket" || fail "the prompt file's text is not the prompt"
  # Paseo 0.21.1 rejects --output-schema combined with --no-wait, and the spawn
  # always runs --no-wait: the schema rides the prompt, asked for as that JSON.
  ! ship_log_has "--output-schema" || fail "the schema rode --output-schema beside --no-wait: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "Reply with exactly this JSON" || fail "the schema fold does not ask for exactly this JSON: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has '{"type":"object"}' || fail "the schema is not in the prompt: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # The agy thread carries --model / --effort, on Paseo's built-in
  # antigravity provider.
  ship_clear_log
  ship_app spawn --role worker --harness agy --model gemini-4-carbon-low --effort high \
    --base feat/x --branch ship/04 --title ship-04 --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the agy spawn failed: $output"
  ship_log_has "--model gemini-4-carbon-low" || fail "the agy thread drops its model: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--thinking high" || fail "the agy thread drops its effort: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--provider antigravity" || fail "the agy spawn is not on the antigravity provider: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "the paseo spawn passes each harness its unattended --mode, and none for pi" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt" harness want
  ship_write "$prompt" 'brief and ticket'

  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0

  # Threads inside nono + dcg must never stall on an interactive dialog: a
  # harness with an unattended mode gets one, and pi has no modes.
  for harness in claude agy codex pi; do
    ship_clear_log
    ship_app spawn --role worker --harness "$harness" --base feat/x \
      --branch "ship-mode-$harness" --title "mode-$harness" --prompt-file "$prompt"
    [ "$status" -eq 0 ] || fail "the $harness spawn failed: $output"
    local log
    log="$(cat "$BATS_TEST_TMPDIR/app.log")"
    case $harness in
    claude) want="--mode bypassPermissions" ;;
    agy) want="--mode full-access" ;;
    codex) want="--mode full-access" ;;
    pi) want="" ;;
    esac
    if [ -n "$want" ]; then
      ship_log_has "$want" || fail "the $harness thread has no $want: $log"
    else
      ! ship_log_has "--mode" || fail "the pi thread carries a --mode: $log"
    fi
  done
}

# Poll the pids the stub recorded for blocking waiters until none is alive; a
# killed waiter is briefly a zombie, so this retries before calling it an orphan.
ship_wait_no_orphans() {
  local file="$1" p i alive
  for i in 1 2 3 4 5 6 7 8 9 10; do
    alive=0
    while read -r p; do
      [ -n "$p" ] || continue
      kill -0 "$p" 2>/dev/null && alive=1
    done <"$file"
    [ "$alive" -eq 0 ] && return 0
    sleep 0.2
  done
  return 1
}

@test "ship-app wait-any returns the first finished id, propagates its exit code, and leaves no orphan waiter" {
  ship_stub_bin
  local waits="$BATS_TEST_TMPDIR/waits" pids="$BATS_TEST_TMPDIR/wait.pids"
  mkdir -p "$waits"
  ship_write "$waits/slow-a" "30 0"
  ship_write "$waits/slow-b" "30 0"
  ship_write "$waits/slow-c" "30 0"
  ship_write "$waits/fast" "0 0"
  ship_write "$waits/boom" "0 1"
  : >"$pids"

  export SHIP_APP=paseo SHIP_STUB_WAIT_DIR="$waits" SHIP_STUB_WAIT_PIDS="$pids"

  # The first thread to finish is reported with its own exit code, and the
  # losing waiters are killed, not orphaned.
  ship_app wait-any slow-a fast slow-b
  [ "$status" -eq 0 ] || fail "wait-any failed: $output"
  [ "$output" = fast ] || fail "wait-any did not print the first-finished id: $output"
  ship_wait_no_orphans "$pids" || fail "a losing waiter outlived wait-any: $(cat "$pids")"

  # A waiter that finishes with an error propagates that exit code.
  : >"$pids"
  ship_app wait-any slow-c boom
  [ "$status" -eq 1 ] || fail "wait-any did not propagate the waiter's exit code: $status $output"
  [ "$output" = boom ] || fail "wait-any did not print the first-finished id: $output"
  ship_wait_no_orphans "$pids" || fail "a losing waiter outlived wait-any: $(cat "$pids")"
}

# bats test_tags=slow
@test "both adapters pass a sha or refs/* base through unchanged and prefix a bare branch" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt" sha=0123456789abcdef0123456789abcdef01234567
  ship_write "$prompt" 'brief and ticket'
  export SHIP_STUB_PASEO_UP=0 SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local app flag base want
  for app in paseo bb; do
    flag=--base; [ "$app" = bb ] && flag=--base-branch
    for base in "$sha" refs/heads/x feat/x; do
      want=$base; [ "$base" = feat/x ] && want=refs/heads/feat/x
      ship_clear_log
      SHIP_APP=$app ship_app spawn --role worker --base "$base" --branch ship/09 \
        --title ship-09 --prompt-file "$prompt"
      [ "$status" -eq 0 ] || fail "$app spawn with base $base failed: $output"
      ship_log_has "$flag $want" \
        || fail "$app did not pass base $base as $want: $(cat "$BATS_TEST_TMPDIR/app.log")"
    done
  done
}

@test "the bb adapter passes harness, model, effort, base, branch and title, and folds the schema into the prompt" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt" schema="$BATS_TEST_TMPDIR/schema.json"
  ship_write "$prompt" 'brief and ticket'
  ship_write "$schema" '{"type":"object","properties":{"verdict":{}}}'

  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1 BB_THREAD_ID=the-1
  ship_app spawn --role worker --harness pi --model home-ai/coder --effort high \
    --base feat/x --branch ship/03 --title ship-03 --prompt-file "$prompt" --schema-file "$schema"
  [ "$status" -eq 0 ] || fail "spawn failed: $output"
  [ "$output" = "bstub-1" ] || fail "spawn did not print the thread id: $output"
  local log; log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  [[ "$log" == *"bb thread spawn --json"* ]] || fail "the start is not bb thread spawn: $log"
  [[ "$log" == *"--provider pi"* ]] || fail "the harness was not passed"
  [[ "$log" == *"--model home-ai/coder"* ]] || fail "the model was not passed"
  [[ "$log" == *"--reasoning-level high"* ]] || fail "the effort was not passed"
  [[ "$log" == *"--title ship-03"* ]] || fail "the title was not passed"
  [[ "$log" == *"--base-branch refs/heads/feat/x"* ]] || fail "the base was not passed"
  [[ "$log" == *"--new-environment worktree"* ]] || fail "the thread is not in a bb worktree environment"
  [[ "$log" == *"--parent-self"* ]] || fail "the thread has no parent for ask-parent to reach"
  [[ "$log" == *"--parent-notifications auto"* ]] || fail "the parent is not woken on outcomes"
  [[ "$log" == *"--permission-mode full"* ]] || fail "the thread does not run unattended"
  [[ "$log" == *"--environment-provider"* ]] && fail "bb refuses --base-branch alongside --environment-provider: $log"
  # bb names the worktree branch itself, so the named branch rides in the prompt.
  ship_log_has "git switch -c ship/03" || fail "the named branch is not carried to the thread: $log"

  # bb has no native output schema: the prompt file it spawns from carries the
  # schema and the exact-JSON instruction the contract names. The stub records
  # that file's content because the adapter's temp file dies with the adapter.
  ship_log_has 'prompt-content: brief and ticket' || fail "the schema fold dropped the original prompt: $log"
  ship_log_has 'Reply with exactly this JSON' || fail "the schema fold does not ask for exactly this JSON: $log"
  ship_log_has '"verdict"' || fail "the schema is not in the prompt: $log"

  # The model read-back is the thread's own, not the one asked for.
  ship_app model bstub-1
  [ "$status" -eq 0 ] || fail "model failed: $output"
  [ "$output" = "bb-model-9" ] || fail "the model read-back is not the thread's: $output"
}

# bats test_tags=slow
@test "the bb adapter maps harness names to bb provider ids" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt"
  ship_write "$prompt" 'brief and ticket'

  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  ship_app spawn --role worker --harness agy --base feat/x --branch ship/05 \
    --title ship-05 --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the agy spawn failed: $output"
  ship_log_has "--provider acp-antigravity" \
    || fail "agy was not mapped to acp-antigravity: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  ship_app spawn --role worker --harness claude --base feat/x --branch ship/06 \
    --title ship-06 --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the claude spawn failed: $output"
  ship_log_has "--provider claude-code" \
    || fail "claude was not mapped to claude-code: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # pi and codex share their harness name with bb's provider id.
  ship_clear_log
  ship_app spawn --role worker --harness codex --base feat/x --branch ship/07 \
    --title ship-07 --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the codex spawn failed: $output"
  ship_log_has "--provider codex" || fail "codex was not passed through: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # An unknown harness fails with a clear message, never a raw provider id.
  ship_clear_log
  ship_app spawn --role worker --harness grok --base feat/x --branch ship/08 \
    --title ship-08 --prompt-file "$prompt"
  [ "$status" -ne 0 ] || fail "an unknown harness was spawned: $output"
  [[ "$output" == *"unknown harness"* ]] || fail "the refusal does not name the harness: $output"
  ! ship_log_has "thread spawn" || fail "the unknown harness still spawned a thread: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

# The ship-app ticket fixtures: a feature directory carrying issues/ and a
# spec, and a role-brief directory standing in for ~/.config/agents/roles.
ship_feature() {
  local feature="$BATS_TEST_TMPDIR/$1"
  mkdir -p "$feature/issues"
  ship_write "$feature/issues/03-exa.md" '# 03: Exa everywhere

ticket body line'
  ship_write "$feature/spec.md" '# the spec'
  mkdir -p "$BATS_TEST_TMPDIR/roles"
  ship_write "$BATS_TEST_TMPDIR/roles/worker.md" 'WORKER BRIEF BODY'
  printf '%s\n%s\n' "$feature/issues/03-exa.md" "$feature/spec.md"
}

# bats test_tags=slow
@test "ship-app spawn assembles the brief, the ticket and the spec path, and names the thread" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature my-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"

  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --harness pi --base feat/x
  [ "$status" -eq 0 ] || fail "the assembled spawn failed: $output"
  [ "$output" = "bstub-1" ] || fail "spawn did not print the thread id: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--title worker 03: Exa everywhere" \
    || fail "the thread is not titled <role> <NN>: <ticket title>: $log"
  ship_log_has "--project proj-1" || fail "bb was spawned without --project: $log"
  ship_log_has "--provider pi" || fail "the harness was not passed: $log"
  ship_log_has "--base-branch refs/heads/feat/x" || fail "the base was not passed: $log"
  ship_log_has 'prompt-content: WORKER BRIEF BODY' \
    || fail "the prompt does not open with the role brief body: $log"
  ship_log_has "ticket body line" || fail "the ticket is not in the prompt: $log"
  ship_log_has "Spec: $spec" || fail "the prompt does not name the spec path: $log"
  ship_log_has "git switch -c my-feature/03" \
    || fail "the branch <feature>/<NN> is not carried to the thread: $log"

  # A repair names its own branch and needs no base of its own.
  ship_clear_log
  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --repair 1
  [ "$status" -eq 0 ] || fail "the repair spawn failed: $output"
  ship_log_has "git switch -c my-feature/03-r1" \
    || fail "the repair branch is not <feature>/<NN>-r<n>: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # A missing role brief is a refusal, never a thread with an invented role.
  ship_clear_log
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/no-roles"
  ship_app spawn --role worker --ticket "$ticket" --spec "$spec"
  [ "$status" -ne 0 ] || fail "a thread started without its role brief: $output"
  [[ "$output" == *"no role brief"* ]] || fail "the refusal does not name the missing brief: $output"
  ! ship_log_has "thread spawn" || fail "the refused spawn still reached bb: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "the paseo spawn receives the assembled prompt, the derived title and branch" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature paseo-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"

  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --harness pi --base feat/x
  [ "$status" -eq 0 ] || fail "the assembled spawn failed: $output"
  [ "$output" = "pstub-1" ] || fail "spawn did not print the thread id: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--title worker 03: Exa everywhere" || fail "the title is not derived: $log"
  ship_log_has "--new-branch paseo-feature/03" || fail "the branch is not <feature>/<NN>: $log"
  ship_log_has "--base refs/heads/feat/x" || fail "the base was not passed: $log"
  ship_log_has "WORKER BRIEF BODY" || fail "the prompt does not open with the role brief: $log"
  ship_log_has "ticket body line" || fail "the ticket is not in the prompt: $log"
  ship_log_has "Spec: $spec" || fail "the prompt does not name the spec path: $log"
}

@test "the paseo checker spawn runs in the caller workspace, zero worktrees and zero throwaway branches" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature ro-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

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
  ! ship_log_has "git switch -c" \
    || fail "the read-only role carries a branch instruction: $log"
}

@test "a read-only spawn carries Target ref in its prompt and --cwd even without a base ref" {
  ship_stub_bin
  export SHIP_STUB_PASEO_UP=0 SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature target-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'
  ship_write "$SHIP_ROLES_DIR/reviewer.md" 'REVIEWER BRIEF BODY'

  # The checker's base defaults to the ticket's branch, and the assembled
  # prompt names that ref, so a cold thread knows what to inspect without a
  # context file.
  export SHIP_APP=bb
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  ship_log_has "Target ref: target-feature/03" \
    || fail "the checker prompt names no target ref: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has 'The working tree is not this ref; read files with `git show <ref>:<path>`.' \
    || fail "the checker prompt does not warn that the working tree is not the ref: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--permission-mode auto" \
    || fail "the checker thread does not run in bb's tightest unattended mode: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # A reviewer on the gated sha names the sha the same way.
  ship_clear_log
  local sha=0123456789abcdef0123456789abcdef01234567
  ship_app spawn --role reviewer --spec "$spec" --base "$sha"
  [ "$status" -eq 0 ] || fail "the reviewer spawn failed: $output"
  ship_log_has "Target ref: $sha" \
    || fail "the reviewer prompt names no target ref: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has 'The working tree is not this ref; read files with `git show <ref>:<path>`.' \
    || fail "the reviewer prompt does not warn that the working tree is not the ref: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--permission-mode auto" \
    || fail "the reviewer thread does not run in bb's tightest unattended mode: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # A worker's --base is the integration branch, not the thread's target:
  # its prompt names no target ref.
  ship_clear_log
  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --base feat/x
  [ "$status" -eq 0 ] || fail "the worker spawn failed: $output"
  ! ship_log_has "Target ref:" || fail "a worker prompt names a target ref: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--permission-mode full" \
    || fail "the writer thread does not run at full permissions: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # Paseo pins the caller workspace for a read-only role even when the spawn
  # names no base ref at all.
  ship_clear_log
  export SHIP_APP=paseo
  unset BB_PROJECT_ID
  local prompt="$BATS_TEST_TMPDIR/prompt.txt"
  ship_write "$prompt" 'brief and ticket'
  cd "$BATS_TEST_TMPDIR/target-feature"
  ship_app spawn --role checker --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the read-only spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--cwd $BATS_TEST_TMPDIR/target-feature" \
    || fail "the read-only spawn does not run in the caller workspace: $log"
  ! ship_log_has "--new-workspace" || fail "the read-only spawn created a workspace: $log"
  ! ship_log_has "--new-branch" || fail "the read-only spawn created a branch: $log"
}

@test "ask-parent messages the parent in each app and refuses with a reason when there is none" {
  ship_stub_bin
  local msg="$BATS_TEST_TMPDIR/msg.txt"
  ship_write "$msg" "I need a decision"

  export SHIP_APP=bb SHIP_STUB_BB_UP=0 SHIP_STUB_BB_PARENT=the-parent-1
  ship_app ask-parent --message-file "$msg"
  [ "$status" -eq 0 ] || fail "the bb ask-parent failed: $output"
  ship_log_has "bb thread tell the-parent-1 --message-file $msg" \
    || fail "the message did not reach the parent: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  export SHIP_STUB_BB_PARENT=
  ship_app ask-parent --message-file "$msg"
  [ "$status" -ne 0 ] || fail "a thread with no parent asked anyway: $output"
  [[ "$output" == *"no parent"* ]] || fail "the refusal does not name the reason: $output"
  ! ship_log_has "thread tell" || fail "the refused ask still messaged: $(cat "$BATS_TEST_TMPDIR/app.log")"

  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 PASEO_PARENT_ID=pstub-parent
  ship_app ask-parent --message-file "$msg"
  [ "$status" -eq 0 ] || fail "the paseo ask-parent failed: $output"
  ship_log_has "paseo send pstub-parent --prompt-file $msg" \
    || fail "the message did not reach the parent: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  unset PASEO_PARENT_ID
  ship_app ask-parent --message-file "$msg"
  [ "$status" -ne 0 ] || fail "a thread with no parent asked anyway: $output"
  [[ "$output" == *"PASEO_PARENT_ID"* ]] || fail "the refusal does not name the reason: $output"
}

# bats test_tags=slow
@test "delete removes the thread and its worktree, and only the merged branch" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0

  local repo="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/file.txt" hello
  git -C "$repo" add file.txt
  git -C "$repo" commit -qm base
  git -C "$repo" worktree add -q -b my-feature/03 "$BATS_TEST_TMPDIR/wt-unmerged"
  git -C "$repo" worktree add -q -b my-feature/04 "$BATS_TEST_TMPDIR/wt-merged"
  # A branch carrying its own commit is not merged into main.
  ship_write "$BATS_TEST_TMPDIR/wt-unmerged/work.txt" wip
  git -C "$BATS_TEST_TMPDIR/wt-unmerged" add work.txt
  git -C "$BATS_TEST_TMPDIR/wt-unmerged" commit -qm wip

  ship_app delete bstub-1 --worktree "$BATS_TEST_TMPDIR/wt-unmerged" \
    --branch my-feature/03 --base main
  [ "$status" -eq 0 ] || fail "the delete failed: $output"
  ship_log_has "bb thread delete bstub-1 --yes" \
    || fail "the thread was not deleted: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ ! -e "$BATS_TEST_TMPDIR/wt-unmerged" ] || fail "the worktree survived the delete"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/03 \
    || fail "the unmerged branch was deleted"

  # The second branch sits at main's tip: merged, so it goes with its worktree.
  ship_clear_log
  ship_app delete bstub-2 --worktree "$BATS_TEST_TMPDIR/wt-merged" \
    --branch my-feature/04 --base main
  [ "$status" -eq 0 ] || fail "the second delete failed: $output"
  [ ! -e "$BATS_TEST_TMPDIR/wt-merged" ] || fail "the merged worktree survived the delete"
  ! git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/04 \
    || fail "the merged branch survived the delete"
}

# A temp repo on main with one commit; prints its path.
ship_git_repo() {
  local repo="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/file.txt" hello
  git -C "$repo" add file.txt
  git -C "$repo" commit -qm base
  printf '%s\n' "$repo"
}

@test "delete judges a branch against --base, not the repository's HEAD" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo
  repo="$(ship_git_repo)"
  git -C "$repo" branch feat/my-feature
  git -C "$repo" worktree add -q -b my-feature/01 "$BATS_TEST_TMPDIR/wt-merged" feat/my-feature
  git -C "$repo" worktree add -q -b my-feature/02 "$BATS_TEST_TMPDIR/wt-unmerged" feat/my-feature
  ship_write "$BATS_TEST_TMPDIR/wt-merged/a.txt" a
  git -C "$BATS_TEST_TMPDIR/wt-merged" add a.txt
  git -C "$BATS_TEST_TMPDIR/wt-merged" commit -qm a
  ship_write "$BATS_TEST_TMPDIR/wt-unmerged/b.txt" b
  git -C "$BATS_TEST_TMPDIR/wt-unmerged" add b.txt
  git -C "$BATS_TEST_TMPDIR/wt-unmerged" commit -qm b
  # my-feature/01 is merged into the feature branch, never into main (HEAD).
  git -C "$repo" update-ref refs/heads/feat/my-feature refs/heads/my-feature/01

  ship_app delete bstub-1 --worktree "$BATS_TEST_TMPDIR/wt-merged" \
    --branch my-feature/01 --base feat/my-feature
  [ "$status" -eq 0 ] || fail "the merged delete failed: $output"
  ! git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/01 \
    || fail "the branch merged into --base survived the delete"

  ship_app delete bstub-2 --worktree "$BATS_TEST_TMPDIR/wt-unmerged" \
    --branch my-feature/02 --base feat/my-feature
  [ "$status" -eq 0 ] || fail "the unmerged delete failed: $output"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/02 \
    || fail "the branch not merged into --base was deleted"
  [[ "$output" == *"kept branch my-feature/02"* ]] || fail "the kept branch was not reported: $output"
}

@test "delete keeps a dirty worktree and its branch, and exits non-zero" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo
  repo="$(ship_git_repo)"
  local wt="$BATS_TEST_TMPDIR/wt-dirty"
  git -C "$repo" worktree add -q -b my-feature/03 "$wt"
  ship_write "$wt/work.txt" uncommitted work

  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/03 --base main
  [ "$status" -ne 0 ] || fail "delete exited 0 over a dirty worktree: $output"
  [ -f "$wt/work.txt" ] || fail "the uncommitted work was discarded"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/03 \
    || fail "the branch did not survive the kept worktree"
  [[ "$output" == *"kept"* ]] || fail "the report does not say the worktree was kept: $output"
}

@test "delete keeps the branch when --base is missing" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo
  repo="$(ship_git_repo)"
  local wt="$BATS_TEST_TMPDIR/wt-nobase"
  git -C "$repo" worktree add -q -b my-feature/04 "$wt"

  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/04
  [ "$status" -ne 0 ] || fail "delete exited 0 without judging the branch: $output"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/04 \
    || fail "the branch was deleted without --base"
  [[ "$output" == *"--base"* ]] || fail "the report does not name --base: $output"
}

# The rendered skill is what every orchestrating harness reads: it names nothing
# of the dotfiles that install it, and each round-6 decision sits in one place.
SHIP_SKILL_TMPL="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl"

@test "the rendered ship skill names no dotfiles, no chezmoi and no retired ship branch" {
  local file="$BATS_TEST_TMPDIR/ship-generic.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  ! grep -nE 'chezmoi|dotfiles|mise run check|ship/<ticket>' "$file" \
    || fail "the rendered skill names the dotfiles or a retired branch: $(grep -nE 'chezmoi|dotfiles|mise run check|ship/<ticket>' "$file")"
}

@test "the rendered ship skill states routes, escalation, ask-parent, CI, no stacking and Lanes" {
  local file="$BATS_TEST_TMPDIR/ship-decisions.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'

  # Routes: one precedence, a model accepted through its harness, and the
  # reviewer kept out of the worker's model family.
  grep -qF "the operator's per-run override beats the orchestrator's choice, which beats the role's default row" "$file" \
    || fail "the route precedence is not stated"
  grep -qF '`role=harness:model` is accepted when that harness lists the model' "$file" \
    || fail "harness:model is not accepted when that harness lists the model"
  grep -qF 'The reviewer is never in the worker'"'"'s model family' "$file" \
    || fail "the reviewer-family rule is missing"

  # Escalation is not a role: one repair, then the same role on the orchestrator's
  # own model, then the operator.
  grep -qF 'Escalation is not a role' "$file" || fail "escalation is not stated as no-role"
  grep -qF "the same role runs once more on the orchestrator's own model" "$file" \
    || fail "the escalated attempt is not the same role on the orchestrator's model"
  grep -qF 'one repair plus one escalated attempt per stage' "$file" \
    || fail "the cap does not count the escalated attempt"
  grep -qF 'asks the operator' "$file" || fail "the run does not stop at the operator"

  # Threads never open dialogs: the decision rides ask-parent and the thread ends
  # blocked for the orchestrator to answer or escalate.
  grep -qF 'Threads never open dialogs' "$file" || fail "the no-dialog rule is missing"
  grep -qF 'ship-app ask-parent --message-file <file>' "$file" \
    || fail "a decision does not ride ask-parent"
  grep -qF 'ends blocked' "$file" || fail "a thread that asks does not end blocked"

  # CI: the optional line read like Gate:, the workflow dispatched on the pushed
  # branch, the PR's checks as the fallback, a red cell inside the repair cap.
  grep -qF '`CI: <workflow file>`' "$file" || fail "the CI line is not named"
  grep -qF 'gh workflow run <file> --ref <branch>' "$file" \
    || fail "the CI workflow is not dispatched on the pushed branch"
  grep -qF 'waits for the checks the draft PR triggers' "$file" \
    || fail "an absent CI line does not fall back to the PR's checks"
  grep -qF 'A red cell goes to a repair worker and counts against the cap' "$file" \
    || fail "a red cell escapes the repair cap"

  # No stacking, and the orchestrator stays out of the primary checkout.
  grep -qF 'refuses to start when the base is not the default branch and the operator did not name it' "$file" \
    || fail "stacking on an unnamed base is not refused"
  grep -qF 'git rev-parse --git-common-dir' "$file" \
    || fail "the primary-checkout refusal does not test the git dirs"
  grep -qF 'create a worktree with `wt` and run `agent <harness>`' "$file" \
    || fail "the refusal does not name the way to open a Lane"

  # Spawning rides ship-app's assembled form; the ad hoc prompt is the escape hatch.
  grep -qF 'ship-app spawn --role worker --ticket <root>/issues/<NN>-<slug>.md --spec <root>/spec.md' "$file" \
    || fail "the worker spawn is not the assembled form"
}

@test "the tracker fallback is docs/specs, and the Local Tracker's home is shared by every worktree" {
  local file="$BATS_TEST_TMPDIR/ship-fallback.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'or `docs/specs/<feature>/` otherwise' "$file" \
    || fail "the fallback root is not docs/specs/<feature>/: $(grep -n 'otherwise' "$file")"
  ! grep -qF '.scratch/' "$file" \
    || fail "the retired scratch root survived: $(grep -n '.scratch' "$file")"
  grep -qF '$(git rev-parse --git-common-dir)/specs/<feature>/' "$file" \
    || fail "the Local Tracker's shared location is not named"
}

@test "delete refuses a dirty worktree before the adapter is called" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt
  repo="$(ship_git_repo)"
  wt="$BATS_TEST_TMPDIR/wt-dirty-pre"
  git -C "$repo" worktree add -q -b my-feature/05 "$wt"
  ship_write "$wt/work.txt" uncommitted work

  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/05 --base main
  [ "$status" -ne 0 ] || fail "delete exited 0 over a dirty worktree: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called for a dirty worktree: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -d "$wt" ] || fail "the dirty worktree was removed"
  [ -f "$wt/work.txt" ] || fail "the uncommitted work was discarded"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/05 \
    || fail "the branch did not survive the refused delete"
}

# bats test_tags=slow
@test "delete keeps everything when the worktree path is gone and no worktree holds the branch" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt
  repo="$(ship_git_repo)"
  git -C "$repo" branch feat/my-feature
  wt="$BATS_TEST_TMPDIR/wt-gone"
  git -C "$repo" worktree add -q -b my-feature/06 "$wt" feat/my-feature
  # The branch sits at the feature branch's tip: merged into --base.
  git -C "$repo" update-ref refs/heads/feat/my-feature refs/heads/my-feature/06
  # The app removes the worktree together with the thread.
  git -C "$repo" worktree remove "$wt"

  cd "$repo"
  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/06 --base feat/my-feature
  [ "$status" -ne 0 ] || fail "delete exited 0 with nothing to check: $output"
  [[ "$output" == *"none has my-feature/06 checked out"* ]] || fail "the refusal names no reason: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called unchecked: $(cat "$BATS_TEST_TMPDIR/app.log")"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/06 \
    || fail "the branch did not survive the refused delete"

  # Without --worktree there is no worktree to vouch for: the merged branch goes.
  ship_app delete bstub-1 --branch my-feature/06 --base feat/my-feature
  [ "$status" -eq 0 ] || fail "the delete failed: $output"
  ship_log_has "bb thread delete bstub-1 --yes" \
    || fail "the thread was not deleted: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/06 \
    || fail "the merged branch survived the delete"
}

@test "delete checks the worktree that holds --branch when the given path is wrong" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt
  repo="$(ship_git_repo)"
  wt="$BATS_TEST_TMPDIR/wt-real"
  git -C "$repo" worktree add -q -b my-feature/07 "$wt"
  ship_write "$wt/work.txt" uncommitted work

  cd "$repo"
  ship_app delete bstub-1 --worktree "$BATS_TEST_TMPDIR/wt-typo" --branch my-feature/07 --base main
  [ "$status" -ne 0 ] || fail "delete exited 0 over the branch's dirty worktree: $output"
  [[ "$output" == *"uncommitted changes"* ]] || fail "the refusal does not name the dirty worktree: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called unchecked: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -f "$wt/work.txt" ] || fail "the uncommitted work was discarded"
}

@test "delete fails closed when git status fails" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt real_git
  repo="$(ship_git_repo)"
  wt="$BATS_TEST_TMPDIR/wt-nostatus"
  git -C "$repo" worktree add -q -b my-feature/08 "$wt"
  real_git="$(command -v git)"
  tee "$BATS_TEST_TMPDIR/bin/git" <<STUB >/dev/null
#!/bin/sh
for a in "\$@"; do [ "\$a" = status ] && exit 128; done
exec "$real_git" "\$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/git"

  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/08 --base main
  [ "$status" -ne 0 ] || fail "a failing git status read as clean: $output"
  [[ "$output" == *"git status failed"* ]] || fail "the refusal names no reason: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called unchecked: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -d "$wt" ] || fail "the worktree was removed"
}

@test "delete finds the lock on a worktree whose path holds a space" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt
  repo="$(ship_git_repo)"
  wt="$BATS_TEST_TMPDIR/wt with space"
  git -C "$repo" worktree add -q -b my-feature/09 "$wt"
  git -C "$repo" worktree lock "$wt"

  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/09 --base main
  [ "$status" -ne 0 ] || fail "a locked worktree with a space in its path was deleted: $output"
  [[ "$output" == *"locked"* ]] || fail "the refusal does not name the lock: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called for a locked worktree: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -d "$wt" ] || fail "the locked worktree was removed"
}

@test "delete refuses an unresolvable --worktree without --branch before the adapter is called" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo
  repo="$(ship_git_repo)"

  cd "$repo"
  ship_app delete bstub-1 --worktree "$BATS_TEST_TMPDIR/wt-nowhere"
  [ "$status" -ne 0 ] || fail "delete exited 0 with no worktree to check: $output"
  [[ "$output" == *"no worktree at $BATS_TEST_TMPDIR/wt-nowhere to check"* ]] \
    || fail "the refusal names no reason: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called unchecked: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "delete refuses a locked worktree whose directory is gone" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  local repo wt
  repo="$(ship_git_repo)"
  wt="$BATS_TEST_TMPDIR/wt-locked-gone"
  git -C "$repo" worktree add -q -b my-feature/10 "$wt"
  git -C "$repo" worktree lock "$wt"
  mv "$wt" "$BATS_TEST_TMPDIR/wt-moved-away"

  cd "$repo"
  ship_app delete bstub-1 --worktree "$wt" --branch my-feature/10 --base main
  [ "$status" -ne 0 ] || fail "a locked prunable worktree was deleted: $output"
  [[ "$output" == *"locked"* ]] || fail "the refusal does not name the lock: $output"
  ! ship_log_has "thread delete" \
    || fail "the adapter was called for a locked worktree: $(cat "$BATS_TEST_TMPDIR/app.log")"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/10 \
    || fail "the branch did not survive the refused delete"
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
  ship_clear_log
  export SHIP_APP=bb SHIP_STUB_BB_UP=0
  ship_app archive bstub-9 --worktree "$BATS_TEST_TMPDIR/wt-dirty" \
    --branch my-feature/05 --base main
  [ "$status" -ne 0 ] || fail "archive exited 0 over a dirty worktree: $output"
  [[ "$output" == *"kept"* ]] || fail "the report does not say the worktree was kept: $output"
  ! ship_log_has "thread archive" || fail "the adapter was called for a dirty worktree: $(cat "$BATS_TEST_TMPDIR/app.log")"
  [ -f "$BATS_TEST_TMPDIR/wt-dirty/d.txt" ] || fail "the uncommitted work was discarded"
  git -C "$repo" show-ref --verify --quiet refs/heads/my-feature/05 \
    || fail "the branch did not survive the kept worktree"

  # The bb adapter archives through bb thread archive: with no worktree to
  # check, the success path reaches the adapter and exits 0.
  ship_clear_log
  ship_app archive bstub-9
  [ "$status" -eq 0 ] || fail "the bb archive failed: $output"
  ship_log_has "bb thread archive bstub-9" \
    || fail "the adapter did not archive through bb: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "the paseo archive and delete archive a dedicated worker workspace and never the caller's Lane" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  local agents="$BATS_TEST_TMPDIR/paseo-agents.json"

  # A finished worker's own worktree workspace is archived with the thread, so
  # no empty worktree workspace survives in the sidebar.
  ship_write "$agents" '[{"id":"pstub-9","workspaceId":"wks-9","cwd":"'"$BATS_TEST_TMPDIR"'/wt"}]'
  export SHIP_STUB_PASEO_AGENTS="$agents"

  ship_app archive pstub-9
  [ "$status" -eq 0 ] || fail "the archive failed: $output"
  ship_log_has "paseo workspace archive wks-9" \
    || fail "the dedicated workspace survived the archive: $(cat "$BATS_TEST_TMPDIR/app.log")"
  # The workspace archive also archives the threads inside it; a second
  # archive of the thread would fail as already archived.
  ! ship_log_has "paseo archive pstub-9" \
    || fail "the thread was archived twice: $(cat "$BATS_TEST_TMPDIR/app.log")"

  ship_clear_log
  ship_app delete pstub-9
  [ "$status" -eq 0 ] || fail "the delete failed: $output"
  ship_log_has "paseo workspace archive wks-9" \
    || fail "the dedicated workspace survived the delete: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "paseo delete pstub-9" \
    || fail "the thread was not deleted: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # A read-only thread shares the caller's workspace: the Lane it runs in is
  # never archived, while the thread itself still goes.
  ship_clear_log
  ship_write "$agents" '[{"id":"pstub-9","workspaceId":"wks-9","cwd":"'"$PWD"'"}]'
  ship_app archive pstub-9
  [ "$status" -eq 0 ] || fail "the archive failed: $output"
  ! ship_log_has "workspace archive" \
    || fail "the caller's Lane was archived: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "paseo archive pstub-9" \
    || fail "the thread was not archived: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # The delete skips the workspace archive for the shared Lane too, and still
  # deletes the thread.
  ship_clear_log
  ship_app delete pstub-9
  [ "$status" -eq 0 ] || fail "the delete failed: $output"
  ! ship_log_has "workspace archive" \
    || fail "the caller's Lane was archived by the delete: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "paseo delete pstub-9" \
    || fail "the thread was not deleted: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

@test "a reviewer spawn with --branch is refused" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature revb-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/reviewer.md" 'REVIEWER BRIEF BODY'

  ship_app spawn --role reviewer --spec "$spec" --base main --branch revb-feature/x
  [ "$status" -ne 0 ] || fail "a reviewer spawned with --branch: $output"
  [[ "$output" == *"a reviewer takes no --branch"* ]] || fail "the refusal names no reason: $output"
  ! ship_log_has "thread spawn" || fail "the refused spawn reached bb"
}

@test "the repair's checker takes no worktree and no branch of its own" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature rep-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

  cd "$BATS_TEST_TMPDIR/rep-feature"
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec" --repair 1
  [ "$status" -eq 0 ] || fail "the repair checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--environment $BATS_TEST_TMPDIR/rep-feature" \
    || fail "the repair's checker does not run in the caller workspace: $log"
  ! ship_log_has "--new-environment" || fail "the read-only spawn created an environment: $log"
  ! ship_log_has "--base-branch" || fail "the read-only spawn carries a new-worktree option: $log"
}

@test "a reviewer spawns without a ticket on the gated base, and refuses without one" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec sha=0123456789abcdef0123456789abcdef01234567
  { read -r ticket; read -r spec; } < <(ship_feature rev-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/reviewer.md" 'REVIEWER BRIEF BODY'

  ship_app spawn --role reviewer --spec "$spec" --base "$sha"
  [ "$status" -eq 0 ] || fail "the ticket-less reviewer spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--title reviewer: rev-feature" || fail "the reviewer is not titled reviewer: <feature>: $log"
  ! ship_log_has "--new-environment" || fail "the reviewer spawn created an environment: $log"
  ! ship_log_has "--base-branch" || fail "the reviewer spawn carries a new-worktree option: $log"
  ship_log_has 'prompt-content: REVIEWER BRIEF BODY' || fail "the prompt does not open with the brief: $log"
  ship_log_has "Spec: $spec" || fail "the prompt does not name the spec: $log"
  ! ship_log_has "git switch -c" || fail "the reviewer carries a branch instruction: $log"

  ship_clear_log
  ship_app spawn --role reviewer --spec "$spec"
  [ "$status" -ne 0 ] || fail "a ticket-less reviewer spawned without --base: $output"
  ! ship_log_has "thread spawn" || fail "the refused spawn reached bb"
}

@test "a post-gate repair worker spawns without a ticket on its named branch" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec ctx
  { read -r ticket; read -r spec; } < <(ship_feature pg-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ctx="$BATS_TEST_TMPDIR/ctx.md"
  ship_write "$ctx" 'reviewer finding: the gated commit leaks a file'

  ship_app spawn --role worker --spec "$spec" --branch pg-feature/review-r1 --context-file "$ctx" --base feat/x
  [ "$status" -eq 0 ] || fail "the post-gate repair spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "git switch -c pg-feature/review-r1" || fail "the named branch is not carried: $log"
  ship_log_has "--title worker: pg-feature/review-r1" || fail "the repair is not titled by its branch: $log"
  ship_log_has 'prompt-content: WORKER BRIEF BODY' || fail "the prompt does not open with the brief: $log"
  ship_log_has "reviewer finding: the gated commit leaks a file" || fail "the context is not in the prompt: $log"
  ship_log_has "Spec: $spec" || fail "the prompt does not name the spec: $log"

  ship_clear_log
  ship_app spawn --role worker --spec "$spec" --branch pg-feature/review-r1
  [ "$status" -ne 0 ] || fail "a ticket-less worker spawned without --context-file: $output"
  ! ship_log_has "thread spawn" || fail "the refused spawn reached bb"
}

@test "the paseo spawn forwards the orchestrator's agent id as PASEO_PARENT_ID" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt"
  ship_write "$prompt" 'brief and ticket'

  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 PASEO_AGENT_ID=agent-orch
  ship_app spawn --role worker --prompt-file "$prompt" --title ship-01
  [ "$status" -eq 0 ] || fail "the spawn failed: $output"
  ship_log_has "--env PASEO_PARENT_ID=agent-orch" \
    || fail "the thread does not carry its parent: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # Outside a Paseo session there is no parent id to forward.
  ship_clear_log
  unset PASEO_AGENT_ID
  ship_app spawn --role worker --prompt-file "$prompt" --title ship-02
  [ "$status" -eq 0 ] || fail "the spawn failed: $output"
  ! ship_log_has "--env PASEO_PARENT_ID" \
    || fail "a parent id was invented outside a Paseo session: $(cat "$BATS_TEST_TMPDIR/app.log")"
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

@test "the bb spawn passes no parent wiring outside a bb thread and refuses without a project" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt"
  ship_write "$prompt" 'brief and ticket'

  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  ship_app spawn --role worker --prompt-file "$prompt" --title ship-01
  [ "$status" -eq 0 ] || fail "the spawn failed: $output"
  ! ship_log_has "--parent-self" \
    || fail "a thread outside a bb thread got parent wiring: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "--parent-notifications" \
    || fail "a thread outside a bb thread got parent notifications: $(cat "$BATS_TEST_TMPDIR/app.log")"

  # Without a project bb refuses the spawn before it reaches the daemon.
  ship_clear_log
  unset BB_PROJECT_ID
  ship_app spawn --role worker --prompt-file "$prompt" --title ship-02
  [ "$status" -ne 0 ] || fail "the spawn proceeded without a project: $output"
  [[ "$output" == *"BB_PROJECT_ID"* ]] || fail "the refusal does not name BB_PROJECT_ID: $output"
  ! ship_log_has "thread spawn" \
    || fail "the refused spawn still reached bb: $(cat "$BATS_TEST_TMPDIR/app.log")"
}

# bats test_tags=slow
@test "a checker or reviewer spawn takes no branch of its own and carries no switch instruction" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature ro-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'
  ship_write "$SHIP_ROLES_DIR/reviewer.md" 'REVIEWER BRIEF BODY'

  # No base: the thread reads the ticket's branch through git, not a checkout.
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"
  ! ship_log_has "--new-branch" || fail "the read-only role got a branch of its own: $log"
  ! ship_log_has "--new-environment" || fail "the read-only spawn created an environment: $log"
  ! ship_log_has "--base-branch" || fail "the read-only spawn carries a new-worktree option: $log"
  ship_log_has "--environment " || fail "the checker does not run in the caller workspace: $log"
  ship_log_has "--title checker 03: Exa everywhere" || fail "the title is not derived: $log"

  # A named base — the gated commit for a reviewer — changes nothing: the
  # read-only thread still takes no environment of its own.
  ship_clear_log
  ship_app spawn --role reviewer --ticket "$ticket" --spec "$spec" --base feat/x
  [ "$status" -eq 0 ] || fail "the reviewer spawn failed: $output"
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"
  ! ship_log_has "--new-environment" || fail "the read-only spawn created an environment: $log"
  ! ship_log_has "--base-branch" || fail "the read-only spawn carries a new-worktree option: $log"
}

@test "spawn appends --context-file under the Orchestrator notes heading" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec ctx
  { read -r ticket; read -r spec; } < <(ship_feature ctx-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ctx="$BATS_TEST_TMPDIR/ctx.md"
  ship_write "$ctx" 'gate stderr: the gate failed on the merged tree'

  ship_app spawn --role worker --ticket "$ticket" --spec "$spec" --repair 1 --context-file "$ctx"
  [ "$status" -eq 0 ] || fail "the spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "## Orchestrator notes" || fail "the context carries no notes heading: $log"
  ship_log_has "gate stderr: the gate failed on the merged tree" \
    || fail "the context file's text is not in the prompt: $log"
}

# The three deterministic core scripts: preflight, verdict and gate. They
# run from the source tree like the dispatcher does.
SHIP_PREFLIGHT="$SHIP_DIR/exact_scripts/executable_ship-preflight"
SHIP_VERDICT="$SHIP_DIR/exact_scripts/executable_ship-verdict"
SHIP_GATE="$SHIP_DIR/exact_scripts/executable_ship-gate"

# Stub mise and gh for the preflight tests: `mise where <spec>` succeeds
# unless SHIP_STUB_MISE_MISSING names the spec; `gh auth status` succeeds
# unless SHIP_STUB_GH_FAIL is set.
ship_core_stub_bin() {
  local stub="$BATS_TEST_TMPDIR/corebin"
  mkdir -p "$stub"
  ship_write "$stub/mise" '#!/bin/sh
[ "$1" = where ] || exit 0
case " ${SHIP_STUB_MISE_MISSING:-} " in *" $2 "*) exit 1 ;; esac
exit 0'
  ship_write "$stub/gh" '#!/bin/sh
exit "${SHIP_STUB_GH_FAIL:-0}"'
  # preflight runs ship-app detect first, so a paseo that answers keeps the
  # deterministic checks reachable; SHIP_STUB_PASEO_UP takes it down.
  ship_write "$stub/paseo" '#!/bin/sh
exit "${SHIP_STUB_PASEO_UP:-0}"'
  chmod +x "$stub/mise" "$stub/gh" "$stub/paseo"
}

# A Lane repo for the preflight tests: a primary checkout on main whose
# AGENTS.md carries a Gate: line, a worktree on feat/my-feature, and a
# feature directory with one clean ticket inside the worktree. Prints the repo
# path; the tests cd into the worktree and run from there.
ship_lane_repo() {
  local repo="$BATS_TEST_TMPDIR/lanerepo"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/AGENTS.md" '# Repo

Gate: mise run check'
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  git -C "$repo" worktree add -q -b feat/my-feature "$BATS_TEST_TMPDIR/lanewt"
  mkdir -p "$BATS_TEST_TMPDIR/lanewt/specs/my-feature/issues"
  ship_write "$BATS_TEST_TMPDIR/lanewt/specs/my-feature/spec.md" '# the spec'
  ship_write "$BATS_TEST_TMPDIR/lanewt/specs/my-feature/issues/01-a.md" '# 01: A

Blocked by: None (can start immediately)

- [ ] one'
  printf '%s\n' "$repo"
}

# Run ship-preflight against the fixture feature directory with the stub bin
# on PATH; the tests cd into the checkout that should answer.
ship_preflight() {
  run env PATH="$BATS_TEST_TMPDIR/corebin:$PATH" SHIP_APP=paseo \
    "$SHIP_PREFLIGHT" "$BATS_TEST_TMPDIR/lanewt/specs/my-feature" "$@"
}

# bats test_tags=slow
@test "ship-preflight prints the JSON summary on a clean Lane" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"

  ship_preflight --base main
  [ "$status" -eq 0 ] || fail "the clean preflight failed: $output"
  [ "$(jq -r .feature <<<"$output")" = my-feature ] || fail "the feature is not named: $output"
  [ "$(jq -r .base <<<"$output")" = main ] || fail "the base is not named: $output"
  [ "$(jq -r .gate <<<"$output")" = "mise run check" ] || fail "the gate is not read from the base: $output"
  [ "$(jq -r .branch <<<"$output")" = feat/my-feature ] || fail "the branch is not named: $output"
  [ "$(jq -r '.tickets | join(",")' <<<"$output")" = 01 ] || fail "the tickets are not listed: $output"
}

# bats test_tags=slow
@test "ship-preflight refuses a missing spec, an empty issues dir, and missing fields" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"
  local root="$BATS_TEST_TMPDIR/lanewt/specs/my-feature"

  rm "$root/spec.md"
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "a missing spec passed: $output"
  [[ "$output" == *"no spec"* ]] || fail "the refusal does not name the spec: $output"

  ship_write "$root/spec.md" '# the spec'
  rm "$root/issues/01-a.md"
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "an empty issues dir passed: $output"
  [[ "$output" == *"carries no ticket"* ]] || fail "the refusal does not name the empty dir: $output"

  ship_write "$root/issues/01-a.md" '# 01: A

- [ ] one'
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "a ticket without a Blocked by line passed: $output"
  [[ "$output" == *"has no Blocked by line"* ]] || fail "the refusal does not name the field: $output"

  ship_write "$root/issues/01-a.md" '# 01: A

Blocked by: None (can start immediately)'
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "a ticket without criteria passed: $output"
  [[ "$output" == *"carries no - [ ] criteria"* ]] || fail "the refusal does not name the criteria: $output"
}

# bats test_tags=slow
@test "ship-preflight refuses a Blocked by cycle and an unknown token, and resolves titles" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"
  local root="$BATS_TEST_TMPDIR/lanewt/specs/my-feature"

  # A cycle: 02 blocked by 03, 03 blocked by 02.
  ship_write "$root/issues/02-b.md" '# 02: B

Blocked by: 03

- [ ] two'
  ship_write "$root/issues/03-c.md" '# 03: C

Blocked by: 02

- [ ] three'
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "a Blocked by cycle passed: $output"
  [[ "$output" == *"cycle"* ]] || fail "the refusal does not name the cycle: $output"

  # An unknown token is refused, never read as none.
  rm "$root/issues/03-c.md"
  ship_write "$root/issues/02-b.md" '# 02: B

Blocked by: 99

- [ ] two'
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "an unknown Blocked by token passed: $output"
  [[ "$output" == *"resolves to no ticket"* ]] || fail "the refusal does not name the token: $output"

  # A title resolves case-insensitively and whitespace-normalised.
  ship_write "$root/issues/02-b.md" '# 02: B

Blocked by: a

- [ ] two'
  ship_preflight --base main
  [ "$status" -eq 0 ] || fail "a Blocked by title was refused: $output"
}

# bats test_tags=slow
@test "ship-preflight refuses the primary checkout, a clashing branch, a missing gate and gh" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null

  # The primary checkout is never the run's.
  cd "$BATS_TEST_TMPDIR/lanerepo"
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "the primary checkout passed: $output"
  [[ "$output" == *"primary"* ]] || fail "the refusal does not name the primary checkout: $output"

  # An integration branch named exactly <feature> clashes with the tickets.
  git -C "$BATS_TEST_TMPDIR/lanerepo" worktree add -q -b my-feature "$BATS_TEST_TMPDIR/clashwt"
  cp -R "$BATS_TEST_TMPDIR/lanewt/specs" "$BATS_TEST_TMPDIR/clashwt/specs"
  cd "$BATS_TEST_TMPDIR/clashwt"
  run env PATH="$BATS_TEST_TMPDIR/corebin:$PATH" SHIP_APP=paseo \
    "$SHIP_PREFLIGHT" "$BATS_TEST_TMPDIR/clashwt/specs/my-feature" --base main
  [ "$status" -ne 0 ] || fail "the clashing branch passed: $output"
  [[ "$output" == *"named exactly my-feature"* ]] || fail "the refusal does not name the clash: $output"

  # The base's AGENTS.md must carry the Gate: line.
  cd "$BATS_TEST_TMPDIR/lanewt"
  printf '# Repo\n' | tee "$BATS_TEST_TMPDIR/lanerepo/AGENTS.md" >/dev/null
  git -C "$BATS_TEST_TMPDIR/lanerepo" add -A
  git -C "$BATS_TEST_TMPDIR/lanerepo" commit -qm "drop the gate"
  ship_preflight --base main
  [ "$status" -ne 0 ] || fail "a missing Gate: line passed: $output"
  [[ "$output" == *"Gate:"* ]] || fail "the refusal does not name the Gate line: $output"

  # gh must authenticate: the run ends in a draft PR.
  ship_write "$BATS_TEST_TMPDIR/lanerepo/AGENTS.md" '# Repo

Gate: mise run check'
  git -C "$BATS_TEST_TMPDIR/lanerepo" add -A
  git -C "$BATS_TEST_TMPDIR/lanerepo" commit -qm "restore the gate"
  export SHIP_STUB_GH_FAIL=1
  ship_preflight --base main
  unset SHIP_STUB_GH_FAIL
  [ "$status" -ne 0 ] || fail "a failing gh auth status passed: $output"
  [[ "$output" == *"gh auth status"* ]] || fail "the refusal does not name gh: $output"
}

@test "ship-preflight fails fast on a stopped daemon, before gh auth status" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"

  # The daemon is down and gh is broken: the detect refusal must win, so a
  # stopped or conflicting daemon strands no later check.
  export SHIP_STUB_PASEO_UP=1 SHIP_STUB_GH_FAIL=1
  ship_preflight --base main
  unset SHIP_STUB_PASEO_UP SHIP_STUB_GH_FAIL
  [ "$status" -ne 0 ] || fail "a stopped daemon passed: $output"
  [[ "$output" == *"ship-app detect fails"* ]] || fail "the refusal does not name the detect step: $output"
  [[ "$output" == *"paseo daemon start"* ]] || fail "the refusal does not carry the start command: $output"
  [[ "$output" != *"gh auth"* ]] || fail "gh auth status ran before the detect: $output"
}

# bats test_tags=slow
@test "ship-preflight refuses a missing Tools: spec with one operator install line" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"
  local root="$BATS_TEST_TMPDIR/lanewt/specs/my-feature"
  ship_write "$root/issues/01-a.md" '# 01: A

Blocked by: None (can start immediately)
Tools: aqua/some/tool@1.0, npm:other@2

- [ ] one'

  export SHIP_STUB_MISE_MISSING="aqua/some/tool@1.0 npm:other@2"
  ship_preflight --base main
  unset SHIP_STUB_MISE_MISSING
  [ "$status" -ne 0 ] || fail "a missing tool spec passed: $output"
  [[ "$output" == *"mise install aqua/some/tool@1.0 npm:other@2"* ]] ||
    fail "the refusal does not print one operator install line: $output"
}

@test "ship-preflight reads Tools: None, none and - as no tools" {
  ship_core_stub_bin
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanewt"
  local root="$BATS_TEST_TMPDIR/lanewt/specs/my-feature" tools

  # A stub mise that fails on these specs would refuse the run if the token
  # reached `mise where`; a clean pass proves it never gets there.
  export SHIP_STUB_MISE_MISSING="None none -"
  for tools in None none -; do
    ship_write "$root/issues/01-a.md" "# 01: A

Blocked by: None (can start immediately)
Tools: $tools

- [ ] one"
    ship_preflight --base main
    [ "$status" -eq 0 ] || fail "Tools: $tools was not read as no tools: $output"
  done
  unset SHIP_STUB_MISE_MISSING
}

@test "ship-verdict accepts the two verdicts and refuses anything else with a retry hint" {
  local f="$BATS_TEST_TMPDIR/verdict.json"

  printf '{"verdict":"pass","finding":"all criteria met"}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 0 ] || fail "a pass verdict failed: $output"
  [ "$output" = pass ] || fail "the verdict is not printed alone: $output"

  printf '{"verdict":"block","finding":"the first unmet criterion"}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 0 ] || fail "a block verdict failed: $output"
  [ "$output" = block ] || fail "the verdict is not printed alone: $output"

  # Prose is malformed: one bounded retry hint, then the caller blocks.
  printf 'The code looks good to me' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "prose did not exit 2: $status $output"
  [[ "$output" == *"Reply once more"* ]] || fail "the retry hint is missing: $output"

  # A verdict outside the enum, a missing finding, an extra key and a
  # non-string finding are all the same schema being ignored.
  printf '{"verdict":"maybe","finding":"x"}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "a verdict outside the enum passed: $output"

  printf '{"verdict":"pass"}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "a missing finding passed: $output"

  printf '{"verdict":"pass","finding":"x","extra":1}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "an extra key passed: $output"

  printf '{"verdict":"pass","finding":42}' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "a non-string finding passed: $output"

  printf '{"verdict":"pass","finding":"ok"}\n{"verdict":"block","finding":"no"}\n' | tee "$f" >/dev/null
  run "$SHIP_VERDICT" "$f"
  [ "$status" -eq 2 ] || fail "a multi-object JSON stream passed: $output"

  run "$SHIP_VERDICT" "$BATS_TEST_TMPDIR/no-such-file"
  [ "$status" -ne 0 ] || fail "a missing output file passed: $output"
}

# bats test_tags=slow
@test "ship-gate propagates the gate's exit code, captures stderr and cleans up" {
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanerepo"
  local sha
  sha=$(git rev-parse HEAD)

  run "$SHIP_GATE" "$sha" --gate 'printf gate-boom >&2; exit 7'
  [ "$status" -eq 7 ] || fail "the gate exit code was not propagated: $status $output"
  [ "$(jq -r .exit <<<"$output")" = 7 ] || fail "the summary does not carry the exit code: $output"
  [ "$(jq -r .sha <<<"$output")" = "$sha" ] || fail "the summary does not carry the gated sha: $output"
  [ "$(jq -r .gate <<<"$output")" = 'printf gate-boom >&2; exit 7' ] ||
    fail "the summary does not carry the gate command: $output"
  [[ "$(jq -r .stderr <<<"$output")" == *gate-boom* ]] || fail "the stderr was not captured: $output"
  ! git worktree list | grep -q ship-gate ||
    fail "the gate worktree survived: $(git worktree list)"

  run "$SHIP_GATE" "$sha" --gate 'true'
  [ "$status" -eq 0 ] || fail "a passing gate failed: $output"
  [ "$(jq -r .exit <<<"$output")" = 0 ] || fail "the summary does not carry exit 0: $output"
}

# bats test_tags=slow
@test "ship-gate appends its detached worktree to MISE_TRUSTED_CONFIG_PATHS" {
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanerepo"
  local sha caller_trust
  sha=$(git rev-parse HEAD)
  caller_trust="$BATS_TEST_TMPDIR/caller-trust"
  mkdir -p "$caller_trust"

  # The gate command runs with the caller's trusted paths kept and its own
  # detached worktree appended: the last entry resolves to the worktree the
  # command runs in, and the caller's entry survives the append.
  run env MISE_TRUSTED_CONFIG_PATHS="$caller_trust" \
    "$SHIP_GATE" "$sha" \
    --gate 'case ":$MISE_TRUSTED_CONFIG_PATHS:" in *":'"$caller_trust"':"*) c=kept ;; *) c=lost ;; esac; last=${MISE_TRUSTED_CONFIG_PATHS##*:}; r=$(cd -- "$last" 2>/dev/null && pwd -P) || r=""; [ "$c" = kept ] && [ "$r" = "$(pwd -P)" ] && echo trusted-both || echo trusted-bad'
  [ "$status" -eq 0 ] || fail "the gate failed: $output"
  [[ "$(jq -r .stderr <<<"$output")" == *trusted-both* ]] ||
    fail "the gate worktree did not join the caller's trusted paths: $output"
}

# bats test_tags=slow
@test "ship-gate keeps the JSON summary its only stdout line when the gate is noisy" {
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanerepo"
  local sha
  sha=$(git rev-parse HEAD)

  # --separate-stderr: bats merges stderr into $output by default; stdout alone
  # is judged as one JSON object while combined gate output lands in .stderr.
  run --separate-stderr "$SHIP_GATE" "$sha" --gate 'printf "gate: verbose stdout lines\n" >&1; printf "gate: a warning\n" >&2; exit 5'
  [ "$status" -eq 5 ] || fail "the gate exit code was not propagated: $status $output"
  jq -e . <<<"$output" >/dev/null || fail "stdout does not parse as one JSON object: $output"
  [ "$(jq -s 'length' <<<"$output")" -eq 1 ] ||
    fail "stdout is not a single JSON value: $output"
  [ "$(jq -r .exit <<<"$output")" = 5 ] || fail "the summary does not carry the exit code: $output"
  [[ "$(jq -r .stderr <<<"$output")" == *"gate: a warning"* ]] ||
    fail "the gate stderr was not captured: $output"
  [[ "$(jq -r .stderr <<<"$output")" == *"gate: verbose stdout lines"* ]] ||
    fail "the gate stdout was not captured in .stderr: $output"
}

# bats test_tags=slow
@test "ship-gate reads the Gate: line from the base and refuses what it cannot run" {
  ship_lane_repo >/dev/null
  cd "$BATS_TEST_TMPDIR/lanerepo"

  # Without --gate the command comes from <base>:AGENTS.md, and it runs there.
  ship_write AGENTS.md '# Repo

Gate: exit 3'
  git add -A
  git commit -qm "declare the gate"
  local sha
  sha=$(git rev-parse HEAD)
  run "$SHIP_GATE" "$sha" --base main
  [ "$status" -eq 3 ] || fail "the base-declared gate did not run: $status $output"
  [ "$(jq -r .gate <<<"$output")" = "exit 3" ] ||
    fail "the gate was not read from the base: $output"

  # An unknown sha is refused before any worktree is created.
  run "$SHIP_GATE" deadbeefdeadbeef --gate 'true'
  [ "$status" -ne 0 ] || fail "an unknown sha passed: $output"

  # A base without the Gate: line is refused.
  git checkout -q -b nogate2
  git rm -q AGENTS.md
  git commit -qm "drop the gate"
  run "$SHIP_GATE" "$sha" --base nogate2
  [ "$status" -ne 0 ] || fail "a missing Gate: line passed: $output"
}

# bats test_tags=slow
@test "ship-gate never aims a git command at the primary checkout from a Lane worktree" {
  ship_lane_repo >/dev/null
  # git reports physical paths, so the deny pattern must be physical too
  # (/var is a symlink to /private/var on macOS).
  local primary
  primary=$(cd "$BATS_TEST_TMPDIR/lanerepo" && pwd -P)
  cd "$BATS_TEST_TMPDIR/lanewt"
  local sha
  sha=$(git rev-parse HEAD)

  # A nono Lane grants the worktree and the common git dir but denies the
  # primary checkout's working tree; a git wrapper fails any command aimed
  # there, the way the sandbox would, so -C into the primary fails the gate.
  local stub="$BATS_TEST_TMPDIR/gatebin"
  mkdir -p "$stub"
  ship_write "$stub/git" "#!/bin/sh
for arg in \"\$@\"; do
  case \$arg in
  \"$primary\"|\"$primary\"/*) exit 128 ;;
  esac
done
exec \"$(command -v git)\" \"\$@\""
  chmod +x "$stub/git"

  run env PATH="$stub:$PATH" "$SHIP_GATE" "$sha" --gate 'true' --base main
  [ "$status" -eq 0 ] || fail "the gate failed from the Lane worktree: $output"
  [ "$(jq -r .exit <<<"$output")" = 0 ] || fail "the summary does not carry exit 0: $output"
}

# The rendered skill delegates the run's mechanical steps to the ship core
# scripts, and routes agy like every other harness: live verification of
# agy 1.6.1 `--model` / `--effort` keeps them, and the model ids carry the
# hyphenated forms the harnesses list.
@test "the rendered ship skill delegates preflight, verdict validation and the gate to the core scripts" {
  local file="$BATS_TEST_TMPDIR/ship.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'scripts/ship-preflight' "$file" || fail "preflight is not delegated"
  grep -qF 'scripts/ship-verdict' "$file" || fail "verdict validation is not delegated"
  grep -qF 'scripts/ship-gate' "$file" || fail "the gate is not delegated"
  grep -qF '{feature, root, spec, tickets_glob, base, gate, branch, tickets}' "$file" \
    || fail "the preflight JSON summary is not named"
  grep -qF '{sha, gate, exit, stderr}' "$file" || fail "the gate JSON summary is not named"
  # The manual forms the scripts replaced are gone.
  ! grep -qF 'git worktree add --detach <gate worktree>' "$file" \
    || fail "the manual gate worktree block survived"
  ! grep -qF 'remove the gate worktree with `git worktree remove' "$file" \
    || fail "the manual gate-worktree cleanup survived"
}

@test "the rendered ship skill's harness table routes agy with model and effort" {
  local file="$BATS_TEST_TMPDIR/ship-agy.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  grep -qF '| `reviewer` | `agy` | `gemini-4-hydrogen` | `high` |' "$file" \
    || fail "the agy row does not state its model and effort"
  ! grep -qF 'takes neither `--model` nor `--thinking`' "$file" \
    || fail "the retired agy no-model caveat survived"
  ! grep -qF 'drops them for agy' "$file" || fail "the retired agy drop caveat survived"
  ! grep -qF 'agy rows are exempt' "$file" || fail "the retired agy exemption survived"
  ! grep -qF 'and neither for agy' "$file" || fail "the agy exception survived the read order"
}

@test "the rendered ship skill spells model ids as the harnesses list them" {
  local file="$BATS_TEST_TMPDIR/ship-models.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'reviewer=claude:claude-sonnet-5-5' "$file" \
    || fail "the override example is not claude-sonnet-5-5"
  ! grep -qF 'claude-sonnet-5.5' "$file" || fail "the dotted model typo survived"
}

@test "the rendered ship skill keeps the draft PR body lean and un-attributed" {
  local file="$BATS_TEST_TMPDIR/ship-pr.md"
  render_with_data "$SHIP_SKILL_TMPL" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'what changed and why' "$file" || fail "the PR body does not state what and why"
  grep -qF 'the gated sha and its exit code' "$file" \
    || fail "the PR body does not carry the gate sha and exit code"
  grep -qF "the checker's and the reviewer's verdicts" "$file" \
    || fail "the PR body does not carry the verdicts"
  grep -qF 'No AI attribution' "$file" || fail "AI attribution is not excluded"
  grep -qF 'no tool or process clutter' "$file" \
    || fail "tool or process clutter is not excluded"
}
