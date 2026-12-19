#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_DISPATCHER="$SHIP_DIR/scripts/executable_ship-app"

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
inspect) echo '{}' ;;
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

@test "the paseo adapter passes harness, model, effort, base, branch and title, and the schema file" {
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
  ship_log_has "--output-schema $schema" || fail "the schema was not attached"
  ship_log_has "--env SHIP_APP=paseo" || fail "the thread does not carry SHIP_APP"
  ship_log_has "--label ship-run=run-7" || fail "the run label is missing"
  ship_log_has "brief and ticket" || fail "the prompt file's text is not the prompt"

  # An agy thread takes no model and no effort, whoever asked for them.
  ship_clear_log
  ship_app spawn --role worker --harness agy --model gemini-4-carbon-low --effort high \
    --base feat/x --branch ship/04 --title ship-04 --prompt-file "$prompt"
  [ "$status" -eq 0 ] || fail "the agy spawn failed: $output"
  ! ship_log_has "--model "|| fail "the agy thread carries a model: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "--thinking "|| fail "the agy thread carries an effort: $(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--provider agy" || fail "the agy spawn is not on the agy provider"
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
      SHIP_APP=$app ship_app spawn --role reviewer --base "$base" --branch ship/09 \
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
  ship_app spawn --role checker --harness pi --model home-ai/coder --effort high \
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

@test "the paseo checker spawn branches off onto a throwaway branch, never a second checkout" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature ro-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ship_log_has "--worktree-mode branch-off" \
    || fail "the read-only worktree is not a branch-off: $log"
  ship_log_has "--new-branch ship-ro/checker-" \
    || fail "the throwaway branch is not ship-ro/<role>-...: $log"
  [[ "$output" == *"throwaway branch ship-ro/checker-"* ]] \
    || fail "the throwaway branch is not named on stderr: $output"
  ship_log_has "--base refs/heads/ro-feature/03" \
    || fail "the branch-off does not start at the ticket's branch: $log"
  ! ship_log_has "--worktree-mode detached" \
    || fail "paseo has no detached worktree mode: $log"
  ! ship_log_has "--worktree-mode checkout-branch" \
    || fail "checkout-branch collides with the worker's checkout of the branch: $log"
  ! ship_log_has "git switch -c" \
    || fail "the read-only role carries a branch instruction: $log"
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
  grep -qF 'agent -w <feature> <harness>' "$file" \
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

@test "a SHIP_RUN_ID with a space or a colon gives a valid paseo branch name" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 SHIP_RUN_ID='run 6: a..b'
  local ticket spec branch
  { read -r ticket; read -r spec; } < <(ship_feature rid-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  branch=$(sed -n 's/.*--new-branch \(ship-ro[^ ]*\).*/\1/p' "$BATS_TEST_TMPDIR/app.log")
  [[ "$branch" == ship-ro/checker-run-6--a.b-* ]] || fail "the run id is not sanitised: $branch"
  git check-ref-format --branch "$branch" >/dev/null || fail "git refuses the branch name: $branch"
}

@test "a repair's checker starts at the repair branch" {
  ship_stub_bin
  export SHIP_APP=bb SHIP_STUB_BB_UP=0 BB_PROJECT_ID=proj-1
  local ticket spec
  { read -r ticket; read -r spec; } < <(ship_feature rep-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

  ship_app spawn --role checker --ticket "$ticket" --spec "$spec" --repair 1
  [ "$status" -eq 0 ] || fail "the repair checker spawn failed: $output"
  ship_log_has "--base-branch refs/heads/rep-feature/03-r1" \
    || fail "the repair's checker does not read the repair branch: $(cat "$BATS_TEST_TMPDIR/app.log")"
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
  ship_log_has "--base-branch $sha" || fail "the gated sha is not the base: $log"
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

@test "two paseo read-only spawns on one base get distinct throwaway branches" {
  ship_stub_bin
  export SHIP_APP=paseo SHIP_STUB_PASEO_UP=0 SHIP_RUN_ID=run-3
  local ticket spec first second
  { read -r ticket; read -r spec; } < <(ship_feature two-feature)
  export SHIP_ROLES_DIR="$BATS_TEST_TMPDIR/roles"
  ship_write "$SHIP_ROLES_DIR/checker.md" 'CHECKER BRIEF BODY'

  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the first spawn failed: $output"
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the second spawn failed: $output"
  first="$(grep -o -- '--new-branch [^ ]*' "$BATS_TEST_TMPDIR/app.log" | sed -n 1p)"
  second="$(grep -o -- '--new-branch [^ ]*' "$BATS_TEST_TMPDIR/app.log" | sed -n 2p)"
  [[ "$first" == "--new-branch ship-ro/checker-run-3-"* ]] || fail "the throwaway is not ship-ro/<role>-<run>-<pid>: $first"
  [ "$first" != "$second" ] || fail "two read-only spawns on one base collide: $first"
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

  # No base: the thread starts at the ticket's branch.
  ship_app spawn --role checker --ticket "$ticket" --spec "$spec"
  [ "$status" -eq 0 ] || fail "the checker spawn failed: $output"
  local log
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"
  ! ship_log_has "--new-branch" || fail "the read-only role got a branch of its own: $log"
  ship_log_has "--base-branch refs/heads/ro-feature/03" \
    || fail "the checker does not start at the ticket's branch: $log"
  ship_log_has "--title checker 03: Exa everywhere" || fail "the title is not derived: $log"

  # A named base — the gated commit for a reviewer — wins over the ticket branch.
  ship_clear_log
  ship_app spawn --role reviewer --ticket "$ticket" --spec "$spec" --base feat/x
  [ "$status" -eq 0 ] || fail "the reviewer spawn failed: $output"
  log="$(cat "$BATS_TEST_TMPDIR/app.log")"
  ! ship_log_has "git switch -c" || fail "the read-only role carries a branch instruction: $log"
  ship_log_has "--base-branch refs/heads/feat/x" || fail "the named base was not passed: $log"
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
