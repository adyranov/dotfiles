#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# Claude's built-in sandbox cannot start inside nono, so a launch that will run
# under nono carries a later --settings source that turns it off; a plain claude
# launch outside nono keeps the rendered settings' sandbox block.

claude_sandbox_fixture() {
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  # A suite run from inside a bb thread must not hand the launcher that thread's storage.
  unset BB_THREAD_STORAGE
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  # The guardrail copy enables the built-in sandbox, as the rendered one does on
  # darwin, so a missing override would be visible in claude's argv.
  printf '{"sandbox":{"enabled":true,"failIfUnavailable":true}}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' \
    "$fake_cfg/dcg/claude-hook.sh" >"$fake_cfg/claude/settings.json"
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
    "$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent" claude "$@"
}

@test "agent claude under nono passes a later --settings that disables the built-in sandbox" {
  claude_sandbox_fixture
  launch_claude -- hello
  [ "$status" -eq 0 ] || fail "the sandboxed claude launch failed: $output"
  [[ "$output" == *"nono argv run --profile claude"* ]] || fail "claude did not run under the claude profile: $output"
  # The override must follow the guardrail settings file: a later --settings
  # source wins over an earlier one, so only this order turns the sandbox off.
  [[ "$output" == *"--settings $BATS_TEST_TMPDIR/xdg/dcg/claude-settings.json --settings {\"sandbox\":{\"enabled\":false,\"failIfUnavailable\":false}"* ]] \
    || fail "claude under nono did not get the sandbox-off override after the guardrail settings: $output"
  [[ "$output" == *"-- claude --settings "* && "$output" == *" hello" ]] || fail "the launch did not reach claude with its args: $output"
  if [ "$(uname -s)" = Darwin ]; then
    # The settings file's autoMode note names the built-in sandbox, so the
    # override restates the boundary nono provides.
    [[ "$output" == *'"autoMode"'* && "$output" == *"nono sandbox"* ]] \
      || fail "the darwin override kept the built-in sandbox autoMode note: $output"
  fi
}

@test "agent claude --no-sandbox keeps the built-in sandbox the settings file enables" {
  claude_sandbox_fixture
  launch_claude --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the unsandboxed claude launch failed: $output"
  [[ "$output" == *"claude argv --settings $BATS_TEST_TMPDIR/xdg/dcg/claude-settings.json hello"* ]] \
    || fail "claude did not get exactly the guardrail settings outside nono: $output"
  [[ "$output" != *'"enabled":false'* ]] || fail "--no-sandbox injected a sandbox-off override: $output"
}

@test "the rendered claude settings keep the built-in sandbox for a plain launch" {
  command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" \
    "$BATS_TEST_TMPDIR/claude-plain.json" \
    '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true
    and (.autoMode.environment | join(" ") | contains("built-in sandbox"))' \
    "$BATS_TEST_TMPDIR/claude-plain.json" >/dev/null \
    || fail "the plain claude settings lost the built-in sandbox: $(jq -c .sandbox "$BATS_TEST_TMPDIR/claude-plain.json")"
}
