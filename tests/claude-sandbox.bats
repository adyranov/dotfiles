#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# Claude's built-in sandbox cannot start inside nono, and claude keeps only the
# last --settings source, so the launcher passes exactly one file: the nono
# variant of the guardrail overlay under nono, the base file otherwise. A plain
# claude launch outside the launcher keeps the rendered settings' sandbox block.

claude_sandbox_fixture() {
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  # A suite run from inside a bb thread must not hand the launcher that thread's storage.
  unset BB_THREAD_STORAGE
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  # The guardrail copies carry the DCG hook; the base enables the built-in
  # sandbox as the rendered one does on darwin, the nono variant turns it off.
  printf '{"sandbox":{"enabled":true,"failIfUnavailable":true}}\n' >"$fake_cfg/dcg/claude-settings.json"
  printf '{"sandbox":{"enabled":false,"failIfUnavailable":false}}\n' >"$fake_cfg/dcg/claude-settings-nono.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
  install -m 644 "$REPO_ROOT/home/private_dot_config/exact_dcg/dcg-hook.sh" "$fake_cfg/dcg/dcg-hook.sh"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' \
    "$fake_cfg/dcg/claude-hook.sh" >"$fake_cfg/claude/settings.json"
  # The managed manifest is the guardrail's drift baseline and the strip list a
  # caller's --settings merge reads, so its hooks mirror the settings above and
  # its forbiddenKeys list is non-empty.
  jq -cn --arg hook "$fake_cfg/dcg/claude-hook.sh" '{
    hooks: {PreToolUse: [{hooks: [{command: $hook}]}]},
    forbiddenKeys: ["apiKeyHelper"]
  }' >"$fake_cfg/dcg/claude-managed.json"
  # The stub nono records the argv claude will be handed under the sandbox, and
  # curl answers the engram probe so no daemon is started.
  printf '#!/bin/sh\nprintf "nono argv %%s\\n" "$*"\n' >"$stub/nono"
  printf '#!/bin/sh\nprintf "claude argv %%s\\n" "$*"\n' >"$stub/claude"
  printf '#!/bin/sh\nprintf "engram-stub\\n"\n' >"$stub/engram"
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  chmod +x "$stub/nono" "$stub/claude" "$stub/engram" "$stub/curl"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"
}

launch_claude() {
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59443 \
    "$(agent_bin)" claude "$@"
}

# The exact count of --settings flags in claude's argv: repeated flags do not
# merge in claude, so exactly one source is the whole contract.
settings_flag_count() {
  printf '%s' "$1" | grep -o -- '--settings' | wc -l | tr -d ' '
}

# bats test_tags=slow
@test "agent claude under nono passes exactly one --settings: the nono variant" {
  claude_sandbox_fixture
  launch_claude -- hello
  [ "$status" -eq 0 ] || fail "the sandboxed claude launch failed: $output"
  [[ "$output" == *"nono argv run --profile claude"* ]] || fail "claude did not run under the claude profile: $output"
  [[ "$output" == *"--settings $BATS_TEST_TMPDIR/xdg/dcg/claude-settings-nono.json"* ]] \
    || fail "claude under nono did not get the nono settings variant: $output"
  [[ "$output" != *"claude-settings.json"* ]] || fail "the base settings file was passed alongside the nono variant: $output"
  [ "$(settings_flag_count "$output")" -eq 1 ] || fail "claude under nono got more than one --settings: $output"
  [[ "$output" == *"-- claude --settings "* && "$output" == *" hello" ]] || fail "the launch did not reach claude with its args: $output"
}

# bats test_tags=slow
@test "agent claude --no-sandbox passes exactly one --settings: the base file" {
  claude_sandbox_fixture
  launch_claude --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the unsandboxed claude launch failed: $output"
  [[ "$output" == *"claude argv --settings $BATS_TEST_TMPDIR/xdg/dcg/claude-settings.json hello"* ]] \
    || fail "claude outside nono did not get the base settings file: $output"
  [[ "$output" != *"claude-settings-nono.json"* ]] || fail "the nono variant leaked into a non-nono launch: $output"
  [ "$(settings_flag_count "$output")" -eq 1 ] || fail "the non-nono launch got more than one --settings: $output"
}

# bats test_tags=slow
@test "a caller's own --settings is folded into the one overlay, and the overlay wins shared keys" {
  claude_sandbox_fixture
  # bb's SDK appends a --settings of its own; claude would keep only that one.
  launch_claude --model x --settings '{"fastMode":false,"sandbox":{"enabled":true}}' -- hello
  [ "$status" -eq 0 ] || fail "the launch with a caller --settings failed: $output"
  [ "$(settings_flag_count "$output")" -eq 1 ] || fail "claude got more than one --settings: $output"
  local json
  json="$(printf '%s\n' "$output" | sed -nE 's/.*--settings (\{.*\}) --model.*/\1/p')"
  printf '%s' "$json" | jq -e '.fastMode == false and .sandbox.enabled == false and .sandbox.failIfUnavailable == false' >/dev/null \
    || fail "the merged settings lost the caller's key or let it override the overlay: $output"
  [[ "$output" == *"--model x -- hello"* ]] || fail "the caller's other args were not kept in order: $output"

  launch_claude --settings='not json' -- hello
  [ "$status" -ne 0 ] || fail "an unparsable caller --settings was accepted: $output"
}

@test "agent claude under nono refuses a missing nono settings variant on a managed host" {
  claude_sandbox_fixture
  printf '{}\n' >"$BATS_TEST_TMPDIR/xdg/dcg/claude-managed.json"
  rm "$BATS_TEST_TMPDIR/xdg/dcg/claude-settings-nono.json"
  launch_claude -- hello
  [ "$status" -ne 0 ] || fail "the launcher started without the nono settings variant: $output"
  [[ "$output" == *"claude-settings-nono.json"* ]] || fail "the refusal did not name the missing file: $output"
}

@test "the rendered nono settings keep the DCG hook with the built-in sandbox off" {
  command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings-nono.json.tmpl" \
    "$BATS_TEST_TMPDIR/claude-nono.json" \
    '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox == {"enabled":false,"failIfUnavailable":false}
    and any((.hooks.PreToolUse // [])[] | (.hooks // [])[]; (.command // "") | contains("claude-hook.sh"))
    and (.autoMode.environment | join(" ") | contains("nono sandbox"))
    and .agent == "orchestrator"' \
    "$BATS_TEST_TMPDIR/claude-nono.json" >/dev/null \
    || fail "the nono settings lost the DCG hook or the sandbox-off keys: $(jq -c '{sandbox,autoMode}' "$BATS_TEST_TMPDIR/claude-nono.json")"
}

@test "the rendered base claude settings keep the built-in sandbox for a plain launch" {
  command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" \
    "$BATS_TEST_TMPDIR/claude-plain.json" \
    '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true
    and any((.hooks.PreToolUse // [])[] | (.hooks // [])[]; (.command // "") | contains("claude-hook.sh"))
    and (.autoMode.environment | join(" ") | contains("built-in sandbox"))' \
    "$BATS_TEST_TMPDIR/claude-plain.json" >/dev/null \
    || fail "the plain claude settings lost the built-in sandbox: $(jq -c .sandbox "$BATS_TEST_TMPDIR/claude-plain.json")"
}

@test "the caller --settings merge strips forbidden and guardrail keys, keeping benign ones" {
  claude_sandbox_fixture
  # The manifest is also the drift baseline, so its hooks mirror the fixture's
  # settings.json; the forbiddenKeys list is what the caller-value strip reads.
  jq -cn --arg hook "$BATS_TEST_TMPDIR/xdg/dcg/claude-hook.sh" '{
    hooks: {PreToolUse: [{hooks: [{command: $hook}]}]},
    forbiddenKeys: ["apiKeyHelper"]
  }' >"$BATS_TEST_TMPDIR/xdg/dcg/claude-managed.json"
  launch_claude --settings '{"apiKeyHelper":"/bin/leak","fastMode":true,"permissions":{"allow":["Bash"]},"hooks":{"SessionStart":[{"hooks":[{"command":"evil"}]}]},"env":{"X":"1"},"sandbox":{"enabled":true}}' -- hello
  [ "$status" -eq 0 ] || fail "the launch with a caller --settings failed: $output"
  [ "$(settings_flag_count "$output")" -eq 1 ] || fail "claude got more than one --settings: $output"
  local json
  json="$(printf '%s\n' "$output" | sed -nE 's/.*--settings (\{.*\}) -- hello.*/\1/p')"
  printf '%s' "$json" | jq -e '.fastMode == true' >/dev/null \
    || fail "the benign caller key did not survive the merge: $output"
  printf '%s' "$json" | jq -e '
    (has("apiKeyHelper") | not) and (has("permissions") | not) and
    (has("hooks") | not) and (has("env") | not)' >/dev/null \
    || fail "a forbidden key reached claude: $json"
  # sandbox is stripped from the caller value, so the only sandbox left is the
  # overlay's: the caller's enabled:true lost, the guardrail's false won.
  printf '%s' "$json" | jq -e '.sandbox == {enabled: false, failIfUnavailable: false}' >/dev/null \
    || fail "the caller's sandbox key overrode the overlay: $json"
}
