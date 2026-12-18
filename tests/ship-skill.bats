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
  unset SHIP_APP SHIP_RUN_ID PASEO_AGENT_ID BB_PROJECT_ID BB_CLI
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
status) exit "${SHIP_STUB_BB_UP:-1}" ;;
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

@test "the bb adapter passes harness, model, effort, base, branch and title, and folds the schema into the prompt" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt" schema="$BATS_TEST_TMPDIR/schema.json"
  ship_write "$prompt" 'brief and ticket'
  ship_write "$schema" '{"type":"object","properties":{"verdict":{}}}'

  export SHIP_APP=bb SHIP_STUB_BB_UP=0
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
  [[ "$log" == *'"name":"ship/03"'* ]] || fail "the branch was not passed to the worktree environment"
  [[ "$log" == *"--environment-provider git-worktree"* ]] || fail "the thread is not in a worktree environment"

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

@test "the bb adapter maps harness names to bb provider ids" {
  ship_stub_bin
  local prompt="$BATS_TEST_TMPDIR/prompt.txt"
  ship_write "$prompt" 'brief and ticket'

  export SHIP_APP=bb SHIP_STUB_BB_UP=0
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
