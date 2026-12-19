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
  # A stopped daemon is a warning, never a failed apply (ADR 0002): the probe
  # warns and exits 0, and so does a failed set.
  grep -Fq "bb plugin list --json" "$out" ||
    fail "the script does not probe the bb daemon before configuring it: $(cat "$out")"
  grep -Fq "warning: bb daemon is stopped" "$out" ||
    fail "a stopped bb daemon does not warn and skip: $(cat "$out")"
  grep -Fq "mise run sync-app-plugins" "$out" ||
    fail "a stopped bb daemon does not point to mise run sync-app-plugins: $(cat "$out")"
  local handler
  handler="$(sed -n '/customAgents.*|| {$/,/^}$/p' "$out")"
  grep -Fqx "  exit 0" <<<"$handler" && ! grep -Fq "exit 1" <<<"$handler" ||
    fail "a failed bb plugin config would fail the apply instead of warning: $(cat "$out")"
  # The value is the JSON array bb validates: id antigravity replaces the shipped
  # bare `agy acp` agent, and the command is the launcher, never the raw binary.
  local json sync_json
  json="$(sed -nE "s/.*set customAgents '(.*)' \|\|.*/\1/p" "$out")"
  [ -n "$json" ] || fail "no single-quoted customAgents JSON found: $(cat "$out")"
  printf '%s' "$json" | jq -e --arg home "$HOME" '
    type == "array"
    and length == 1
    and .[0].id == "antigravity"
    and .[0].displayName == "Antigravity"
    and .[0].command == ($home + "/.local/bin/agent")
    and .[0].args == ["agy", "acp"]
    and .[0].dialect == "antigravity"
    and .[0].supportsManualCompaction == true
  ' >/dev/null || fail "the customAgents entry is wrong: $json"
  # Parity: .mise/tasks/sync-app-plugins must push the exact same customAgents JSON.
  sync_json="$(bash -c '
    eval "$(sed -n "/^sync_bb_acp_agent()/,/^}/p" "$1")"
    bb() { [ "$1" = plugin ] && [ "$2" = config ] && printf "%s\n" "$6"; }
    sync_bb_acp_agent
  ' _ "$REPO_ROOT/.mise/tasks/sync-app-plugins")"
  jq -en --argjson a "$json" --argjson b "$sync_json" '$a == $b' >/dev/null ||
    fail "sync-app-plugins customAgents drifted from run_onchange_after_85: 85=$json sync=$sync_json"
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
