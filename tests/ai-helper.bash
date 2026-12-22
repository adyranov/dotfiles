# Shared launcher fixtures for the ai-* suites: sourced via load, never run as a suite.

# The launcher's sandbox fixtures: a stub PATH that records nono's argv and cwd,
# stub harnesses that record theirs, a stub curl answering the engram probe, and
# a fake HOME. $BATS_TEST_TMPDIR/{bin,xdg,home} hold them.
launcher_fixture() {
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  # A suite run from inside a bb thread must not hand the launcher that thread's storage.
  unset BB_THREAD_STORAGE
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{"sandbox":{"enabled":false}}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
  install -m 644 "$REPO_ROOT/home/private_dot_config/exact_dcg/dcg-hook.sh" "$fake_cfg/dcg/dcg-hook.sh"
  # No claude-managed.json here, so the guardrail fallback probe reads this file.
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' \
    "$fake_cfg/dcg/claude-hook.sh" >"$fake_cfg/claude/settings.json"
  # Stubs win over the real PATH: nono records the argv and the cwd it was handed,
  # and curl answers the engram health probe so no daemon is started.
  cat >"$stub/nono" <<'STUB'
#!/bin/sh
printf 'nono cwd %s\nnono argv %s\n' "$(pwd)" "$*"
STUB
  printf '#!/bin/sh\nprintf "pi argv %%s\\n" "$*"\n' >"$stub/pi"
  printf '#!/bin/sh\nprintf "claude argv %%s\\n" "$*"\n' >"$stub/claude"
  printf '#!/bin/sh\nprintf "engram-stub\\n"\n' >"$stub/engram"
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  chmod +x "$stub/nono" "$stub/pi" "$stub/claude" "$stub/engram" "$stub/curl"
}

# Run the launcher through the fixture with no inherited sandbox marker.
launch_unsandboxed() {
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    "$(agent_bin)" "$@"
}
