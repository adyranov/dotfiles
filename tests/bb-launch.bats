#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

BB_ENV_TEMPLATE="$REPO_ROOT/home/private_dot_local/share/bb/modify_private_env.json"
BB_ACP_SCRIPT="$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_85_bb-acp-custom-agent.sh.tmpl"

@test "bb's codex provider launches through the launcher when the codex toolchain is on" {
  local out="$BATS_TEST_TMPDIR/bb-env.json"
  render_modify_with_stdin "$BB_ENV_TEMPLATE" '{
    "env": {
      "BB_SERVER_BIND_HOST": "0.0.0.0",
      "BB_CODEX_BRIDGE_APP_SERVER_COMMAND": "/usr/local/bin/codex",
      "BB_CODEX_BRIDGE_APP_SERVER_ARGS": "hand-added",
      "OPENAI_API_KEY": "keep-me"
    }
  }' "$out" '{"toolchains":{"codex":true}}' || fail "the bb env render failed: $(cat "$out" 2>/dev/null)"
  jq -e '
    # bb 0.51 validates the file as a strict object holding one env map.
    (keys == ["env"])
    and .env.BB_SERVER_BIND_HOST == "127.0.0.1"
    and (.env.BB_CODEX_BRIDGE_APP_SERVER_COMMAND | endswith("/.local/bin/agent"))
    # The bridge parses ARGS as a JSON array; a command without args would start
    # the launcher with none, so the codex words must be part of the managed args.
    and (.env.BB_CODEX_BRIDGE_APP_SERVER_ARGS | fromjson) == ["codex", "app-server"]
    # Hand-added credentials and the other managed launch paths survive.
    and .env.OPENAI_API_KEY == "keep-me"
    and (.env.BB_PI_BRIDGE_COMMAND | endswith("/.local/bin/agent"))
    and (.env.BB_PI_BRIDGE_ARGS | fromjson) == ["pi"]
    # No managed launch path may name a raw harness binary: only the launcher
    # puts nono in front of one.
    and ([.env.BB_CODEX_BRIDGE_APP_SERVER_COMMAND] | all(test("/codex$") | not))
  ' "$out" >/dev/null || fail "the bb env is wrong: $(jq -c 'del(.env.OPENAI_API_KEY)' "$out")"
}

@test "a host without the codex toolchain gets no codex bridge env" {
  local out="$BATS_TEST_TMPDIR/bb-env-nocodex.json"
  render_modify_with_stdin "$BB_ENV_TEMPLATE" '{"env":{}}' "$out" '{"toolchains":{"codex":false}}' ||
    fail "the bb env render failed: $(cat "$out" 2>/dev/null)"
  jq -e '
    (.env | has("BB_CODEX_BRIDGE_APP_SERVER_COMMAND") | not)
    and (.env | has("BB_CODEX_BRIDGE_APP_SERVER_ARGS") | not)
    and (.env.BB_PI_BRIDGE_COMMAND | endswith("/.local/bin/agent"))
  ' "$out" >/dev/null || fail "a codex-less host still got codex bridge env: $(cat "$out")"
}

@test "the bb ACP custom-agent script points antigravity at the launcher" {
  local out="$BATS_TEST_TMPDIR/bb-acp.sh"
  render_with_data "$BB_ACP_SCRIPT" "$out" '{"host":{"interactive":true},"toolchains":{"bb":true,"agy":true}}' ||
    fail "the custom-agent script render failed: $(cat "$out" 2>/dev/null)"
  grep -Fq "bb plugin config provider-acp set customAgents" "$out" ||
    fail "the script does not push the customAgents setting: $(cat "$out")"
  # A stopped daemon is a warning, never a failed apply (ADR 0002), while a
  # live daemon rejecting `bb plugin config` fails closed (exit 1) so bb is not
  # silently left on bare unwrapped `agy acp`.
  grep -Fq "bb plugin list --json" "$out" ||
    fail "the script does not probe the bb daemon before configuring it: $(cat "$out")"
  grep -Fq "warning: bb daemon is stopped" "$out" ||
    fail "a stopped bb daemon does not warn and skip: $(cat "$out")"
  grep -Fq "mise run sync-app-plugins" "$out" ||
    fail "a stopped bb daemon does not point to mise run sync-app-plugins: $(cat "$out")"
  # The shared helper fails closed on a live daemon's rejection, and the call
  # site turns that into exit 1 so the apply is not silently left on bare
  # unwrapped `agy acp`.
  local handler
  handler="$(sed -n '/customAgents.*|| {$/,/^}$/p' "$out")"
  grep -Fqx "    return 1" <<<"$handler" && ! grep -Fq "exit 0" <<<"$handler" ||
    fail "a failed bb plugin config on a live daemon must fail the push: $(cat "$out")"
  grep -Fq "app_sync_bb_acp" "$out" && grep -Fq "|| exit 1" "$out" ||
    fail "the custom-agent push does not exit 1 on a live daemon: $(cat "$out")"
  # The declared base table is the single-quoted argument; the helper adds the
  # launcher command at run time, so id antigravity replaces the shipped bare
  # `agy acp` agent and the command is never the raw binary.
  local json
  json="$(sed -nE "s/.*app_sync_bb_acp '(.*)' \|\| exit 1/\1/p" "$out")"
  [ -n "$json" ] || fail "no single-quoted customAgents JSON found: $(cat "$out")"
  printf '%s' "$json" | jq -e '
    .id == "antigravity"
    and .displayName == "Antigravity"
    and .args == ["agy", "acp"]
    and .dialect == "antigravity"
    and .supportsManualCompaction == true
  ' >/dev/null || fail "the customAgents base entry is wrong: $json"
  grep -Fq -- '--arg command "$HOME/.local/bin/agent"' "$out" ||
    fail "the helper does not build the entry command from the launcher path: $(cat "$out")"
}

@test "sync-app-plugins reconciles missing plugins, pushes customAgents from apps.toml, and fails closed on live config error" {
  local stub="$BATS_TEST_TMPDIR/bin" log="$BATS_TEST_TMPDIR/calls.log"
  mkdir -p "$stub"
  local acp_json
  acp_json="$(chezmoi_data -c '.ai.apps.bb.acp_antigravity')"
  cat >"$stub/chezmoi" <<EOF
#!/usr/bin/env bash
printf '{"toolchains":{"bb":true,"agy":true,"claude":true,"codex":true,"paseo":true},"ai":{"apps":{"bb":{"plugins":["docs","tasks"],"acp_antigravity":%s},"paseo":{"plugins":["moyf/sidechat","tomgrin10/follow-up"]}}}}\n' '$acp_json'
EOF
  cat >"$stub/bb" <<'EOF'
#!/usr/bin/env bash
printf 'bb %s\n' "$*" >>"$SYNC_TEST_LOG"
if [ "$1" = plugin ] && [ "$2" = list ]; then
  [ "${BB_STOPPED:-0}" = 0 ] || exit 1
  printf '{"plugins":[{"id":"simple-notes","source":"builtin:docs"},{"id":"connect","status":"running","enabled":true},{"id":"user-installed"}]}\n'
  exit 0
fi
if [ "$1" = plugin ] && [ "$2" = config ] && [ "$3" = provider-acp ]; then
  [ "${BB_CONFIG_FAIL:-0}" = 0 ] || exit 1
  printf '%s\n' "$6" >"$SYNC_TEST_ACP_OUT"
  exit 0
fi
exit 0
EOF
  cat >"$stub/paseo" <<'EOF'
#!/usr/bin/env bash
printf 'paseo %s\n' "$*" >>"$SYNC_TEST_LOG"
if [ "$1" = plugin ] && [ "$2" = ls ]; then
  [ "${PASEO_STOPPED:-0}" = 0 ] || exit 1
  printf '[{"id":"paseo-sidechat","installation":{"identity":{"registry":{"id":"moyf/sidechat"}}}}]\n'
  exit 0
fi
exit 0
EOF
  chmod +x "$stub/chezmoi" "$stub/bb" "$stub/paseo"

  # Live daemons: installs only missing declared plugins and pushes customAgents.
  run env PATH="$stub:$PATH" SYNC_TEST_LOG="$log" SYNC_TEST_ACP_OUT="$BATS_TEST_TMPDIR/acp.json" \
    "$REPO_ROOT/.mise/tasks/sync-app-plugins"
  [ "$status" -eq 0 ] || fail "sync-app-plugins failed with live daemons: $output"
  grep -Fqx "bb plugin install tasks --yes" "$log" || fail "missing bb plugin not installed: $(cat "$log")"
  ! grep -Fq "bb plugin install docs" "$log" || fail "installed bb plugin was re-installed: $(cat "$log")"
  grep -Fqx "bb settings general telemetryEnabled false" "$log" || fail "bb telemetry was not disabled: $(cat "$log")"
  grep -Fqx "bb plugin disable connect" "$log" || fail "bb connect relay plugin was not disabled: $(cat "$log")"
  grep -Fqx "bb plugin config provider-claude-code set memoryEnabled false" "$log" || fail "bb claude native memory was not disabled: $(cat "$log")"
  grep -Fqx "bb plugin config provider-codex set memoryEnabled false" "$log" || fail "bb codex native memory was not disabled: $(cat "$log")"
  grep -Fqx "paseo plugin install tomgrin10/follow-up" "$log" || fail "missing paseo plugin not installed: $(cat "$log")"
  ! grep -Fq "paseo plugin install moyf/sidechat" "$log" || fail "installed paseo plugin was re-installed: $(cat "$log")"
  jq -e --arg home "$HOME" 'length == 1 and .[0].id == "antigravity" and .[0].command == ($home + "/.local/bin/agent")' \
    "$BATS_TEST_TMPDIR/acp.json" >/dev/null || fail "customAgents JSON mismatch: $(cat "$BATS_TEST_TMPDIR/acp.json")"

  # Stopped daemons: warn and exit 0.
  run env PATH="$stub:$PATH" SYNC_TEST_LOG="$log" SYNC_TEST_ACP_OUT="$BATS_TEST_TMPDIR/acp.json" \
    BB_STOPPED=1 PASEO_STOPPED=1 "$REPO_ROOT/.mise/tasks/sync-app-plugins"
  [ "$status" -eq 0 ] || fail "stopped daemons failed sync-app-plugins: $output"
  [[ "$output" == *"warning: bb daemon is stopped"* ]] || fail "missing stopped bb warning: $output"
  [[ "$output" == *"warning: paseo daemon is stopped"* ]] || fail "missing stopped paseo warning: $output"

  # Live bb daemon rejecting customAgents: fail non-zero.
  run env PATH="$stub:$PATH" SYNC_TEST_LOG="$log" SYNC_TEST_ACP_OUT="$BATS_TEST_TMPDIR/acp.json" \
    BB_CONFIG_FAIL=1 "$REPO_ROOT/.mise/tasks/sync-app-plugins"
  [ "$status" -ne 0 ] || fail "live bb config failure exited 0: $output"
}

@test "the bb ACP custom-agent script renders empty without the bb or agy toolchain" {
  local out="$BATS_TEST_TMPDIR/bb-acp-off.sh"
  render_with_data "$BB_ACP_SCRIPT" "$out" '{"toolchains":{"bb":true,"agy":false}}' ||
    fail "the custom-agent script render failed"
  [ ! -s "$out" ] || fail "an agy-less host still got the custom-agent script: $(cat "$out")"
  render_with_data "$BB_ACP_SCRIPT" "$out" '{"toolchains":{"bb":false,"agy":true}}' ||
    fail "the custom-agent script render failed"
  [ ! -s "$out" ] || fail "a bb-less host still got the custom-agent script: $(cat "$out")"
}
