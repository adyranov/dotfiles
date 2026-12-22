#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Control-app renders: the bb and paseo configs, their plugin reconciliation, XDG targets and exports.

@test "ai/apps.toml declares the curated Control App plugins and no memory plugin" {
  local bb paseo
  bb="$(chezmoi_data -c '.ai.apps.bb.plugins')"
  paseo="$(chezmoi_data -c '.ai.apps.paseo.plugins')"
  # The exact bb-official set, memory excluded so Engram stays the one memory
  # store (ADR 0002).
  [ "$bb" = '["browser-automation","tasks","docs","github","workflows"]' ] \
    || fail "ai/apps.toml declares the wrong bb plugins: $bb"
  # Audited getpaseo/plugins entries only (review.score >= 3, ADR 0002).
  [ "$paseo" = '["roundreddot/better-paseo","moyf/sidechat","aborakati/usage-monitor","tomgrin10/follow-up","nightwatcher314/tree-sidebar","babo-jeonguk/usage-auto-resume","omercnet/shared-browser","maya8237/workflows","devbrother2024/coordinator-board"]' ] \
    || fail "ai/apps.toml declares the wrong paseo plugins: $paseo"
  ! grep -qi memory <<<"$bb$paseo" || fail "a memory plugin is declared: bb=$bb paseo=$paseo"
}

# bats test_tags=slow
@test "the control-app plugin script installs only the declared plugins and warns when a daemon is stopped" {
  local out="$BATS_TEST_TMPDIR/app-plugins.sh"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":true,"claude":true,"codex":true,"paseo":true}}' || fail "the plugin script render failed: $(cat "$out" 2>/dev/null)"
  # The declared lists drive the shared sync helper's reconciliation verbatim,
  # so a plugin the UI installed is never uninstalled and every declared one is
  # reconciled.
  grep -Fq "app_sync_bb 'browser-automation tasks docs github workflows'" "$out" \
    || fail "the bb plugin reconciliation is not the declared list: $(cat "$out")"
  grep -Fq "bb settings general telemetryEnabled false" "$out" \
    || fail "bb telemetry is not disabled: $(cat "$out")"
  grep -Fq "bb plugin disable connect" "$out" \
    || fail "bb connect relay plugin is not disabled: $(cat "$out")"
  grep -Fq "bb plugin config provider-claude-code set memoryEnabled false" "$out" \
    || fail "bb claude native memory is not disabled: $(cat "$out")"
  grep -Fq "bb plugin config provider-codex set memoryEnabled false" "$out" \
    || fail "bb codex native memory is not disabled: $(cat "$out")"
  grep -Fq "app_sync_paseo 'roundreddot/better-paseo moyf/sidechat aborakati/usage-monitor tomgrin10/follow-up nightwatcher314/tree-sidebar babo-jeonguk/usage-auto-resume omercnet/shared-browser maya8237/workflows devbrother2024/coordinator-board'" "$out" \
    || fail "the paseo plugin reconciliation is not the declared list: $(cat "$out")"
  # A stopped daemon is a warning, never a failed apply (ADR 0002).
  grep -Fq "warning: bb daemon is stopped" "$out" || fail "a stopped bb daemon does not warn: $(cat "$out")"
  grep -Fq "warning: paseo daemon is stopped" "$out" || fail "a stopped paseo daemon does not warn: $(cat "$out")"
  ! grep -Fq "exit 1" "$out" || fail "the plugin script fails the apply instead of warning: $(cat "$out")"
  # Each app renders only when its toolchain is on.
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":false,"paseo":true}}' || fail "the paseo-only render failed"
  grep -Fq "app_sync_paseo '" "$out" || fail "a paseo host lost the paseo plugin reconciliation: $(cat "$out")"
  ! grep -Fq "app_sync_bb '" "$out" || fail "a paseo-only host still reconciles bb plugins: $(cat "$out")"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":true,"paseo":false}}' || fail "the bb-only render failed"
  ! grep -Fq "app_sync_paseo '" "$out" || fail "a bb-only host still reconciles paseo plugins: $(cat "$out")"
}

@test "paseo launches every harness through the launcher, one provider each" {
  local out="$BATS_TEST_TMPDIR/paseo-providers.json"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/paseo/modify_config.json" '' "$out" \
    || fail "the paseo render failed: $(cat "$out")"
  jq -e --arg launcher "$HOME/.local/bin/agent" '
    [.agents.providers | to_entries[] | select(.value.command)] as $managed
    | ($managed | length) == 4
      and (($managed | map(.key) | sort) == ["antigravity", "claude", "codex", "pi"])
      # Every launch path is the launcher plus a harness the launcher accepts, so
      # paseo cannot start a binary that skips nono.
      and (all($managed[]; .value.command[0] == $launcher))
      and (all($managed[]; .value.command[1] | IN("pi", "claude", "cc", "agy", "codex")))
      # The harness is the provider: no id is a thread variant of another.
      and (all($managed[]; .key | endswith("-thread") | not))
      # paseoTools does not inherit through `extends`, so each provider states it.
      and (all($managed[]; .value.paseoTools.enabled == true))
      # Paseo 0.21.1 restricts `extends` to built-in provider ids (or "acp"):
      # `antigravity` is a bundled plugin provider, so it must NOT set `extends`.
      and (([.agents.providers[] | select(has("extends")) | .extends] - ["claude", "codex", "pi", "acp"]) | length == 0)
      and (all(.agents.providers[] | select(.extends == "codex"); .command != null and .label != null))
  ' "$out" >/dev/null \
    || fail "the paseo provider table is wrong: $(jq -c '.agents.providers' "$out")"
  # codex is the built-in id the repo now wraps: it launches through the launcher,
  # and every other built-in id stays off.
  jq -e --arg launcher "$HOME/.local/bin/agent" '.agents.providers.codex
    | .enabled == true and .extends == "codex"
    and .command == [$launcher, "codex"]' "$out" >/dev/null \
    || fail "the codex paseo provider is not the wrapped built-in: $(jq -c '.agents.providers.codex' "$out")"
  # antigravity overrides Paseo's bundled plugin provider without `extends`
  # (Paseo 0.21.1 rejects extends="antigravity"), keeping Full access and native
  # model discovery, and no duplicate custom "agy" provider exists.
  jq -e --arg launcher "$HOME/.local/bin/agent" '(.agents.providers.antigravity
    | .enabled == true and (has("extends") | not)
    and .command == [$launcher, "agy", "acp"])
    and (.agents.providers | has("agy") | not)' "$out" >/dev/null \
    || fail "the antigravity paseo provider is not the wrapped bundled plugin: $(jq -c '.agents.providers | {antigravity, agy}' "$out")"
  jq -e '.agents.providers as $p
    | all("copilot", "muse", "opencode", "omp"; $p[.].enabled == false)' "$out" >/dev/null \
    || fail "a built-in paseo provider stayed on: $(jq -c '[.agents.providers | to_entries[] | select(.value.enabled | not) | .key]' "$out")"
  # One launch bundle per provider, and each names its own id.
  jq -e '(.daemon.agentProfiles | length) == 4
    and (all(.daemon.agentProfiles[]; has("id") and has("name") and has("notes") and (.provider == .id)))
    and .pluginsEnabled == true' "$out" >/dev/null \
    || fail "the paseo agentProfiles or pluginsEnabled are wrong: $(jq -c '{agentProfiles: .daemon.agentProfiles, pluginsEnabled}' "$out")"
}

@test "paseo keeps unmanaged config, replaces the managed sections and always binds loopback" {
  local tmpl="$REPO_ROOT/home/private_dot_local/share/paseo/modify_config.json"
  local clean="$BATS_TEST_TMPDIR/paseo-clean.json" merged="$BATS_TEST_TMPDIR/paseo-merged.json"
  local port listen
  port="$(chezmoi_data -r '.ai.apps.paseo.port')"
  listen="127.0.0.1:$port"
  render_modify_with_stdin "$tmpl" '' "$clean" || fail "the empty-config render failed"
  render_modify_with_stdin "$tmpl" '{
    "daemon": {
      "listen": "0.0.0.0:9999",
      "auth": { "password": "$2b$12$existinghash" },
      "relay": { "enabled": true, "endpoint": "wss://relay.example" },
      "mcp": { "enabled": false, "injectIntoAgents": false }
    },
    "agents": {
      "skills": { "selection": { "mode": "all" } },
      "providers": { "ghost-reviewer": { "command": ["/retired/ghost"], "enabled": true } }
    },
    "uiSidebar": { "width": 320 }
  }' "$merged" || fail "the hostile render failed: $(cat "$merged")"
  jq -e --arg listen "$listen" '
    input as $clean
    | .daemon.auth.password == "$2b$12$existinghash"
    and .uiSidebar.width == 320
    and .daemon.listen == $listen
    and .daemon.relay.enabled == false
    and (.daemon.mcp | (.enabled == true and .injectIntoAgents == true))
    and .agents.skills.selection == {mode: "custom", skills: []}
    # A stored provider the managed set does not name is retired or hand-added, and a
    # stored provider shadowing a managed id is stale: neither survives, while
    # everything unmanaged stays.
    and (.agents.providers | has("ghost-reviewer") | not)
    and .agents.providers == $clean.agents.providers
    and .daemon.agentProfiles == $clean.daemon.agentProfiles
  ' "$merged" "$clean" >/dev/null \
    || fail "the hostile config kept a managed key or lost a user key: $(cat "$merged")"
  # Paseo 0.22's SessionScope is a runtime protocol boundary the daemon enforces
  # per connection, not a config.json key: the strict v1 schema carries no scope
  # or isolation key, so one pasted into this template would fail the daemon's
  # config load at start. Neither render may carry one.
  jq -e '[paths | map(tostring) | join(".") | select(test("(?i)session_?scope"))] == []' \
    "$clean" "$merged" >/dev/null \
    || fail "the rendered paseo config carries a SessionScope key the strict schema rejects"
}

@test "bb loads the shared skills, binds loopback and hands claude to the launcher" {
  local out="$BATS_TEST_TMPDIR/bb-config.json" env="$BATS_TEST_TMPDIR/bb-env.json" port
  port="$(chezmoi_data -r '.ai.apps.bb.port')"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/bb/modify_config.json" '{
    "sharedSkillRoots": { "user": ["/hand/added"], "project": [".hand/added"] },
    "customModels": [{ "providerId": "claude-code", "model": "claude-x" }]
  }' "$out" || fail "the bb config render failed: $(cat "$out")"
  # The user root is home-relative, which is how bb resolves a `user` root.
  jq -e '
    .sharedSkillRoots.user == [".config/agents/skills"]
    and .sharedSkillRoots.project == []
    and (.customModels | length) == 1
  ' "$out" >/dev/null || fail "the bb config kept a hand-added skill root or lost a user key: $(cat "$out")"

  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/bb/modify_private_env.json" '{
    "env": {
      "BB_SERVER_BIND_HOST": "0.0.0.0",
      "BB_CLAUDE_CODE_EXECUTABLE": "/usr/local/bin/claude",
      "OPENAI_API_KEY": "keep-me"
    }
  }' "$env" || fail "the bb env render failed: $(cat "$env")"
  jq -e --arg port "$port" '
    # bb 0.51 validates this file as a strict object holding one env map.
    (keys == ["env"])
    and .env.BB_SERVER_BIND_HOST == "127.0.0.1"
    and (.env.BB_SERVER_PORT | tostring) == $port
    and .env.OPENAI_API_KEY == "keep-me"
    and (.env.BB_CLAUDE_CODE_EXECUTABLE | endswith("/agent-claude"))
    # No managed launch path may name a raw harness binary: only the launcher puts
    # nono in front of one.
    and ([.env.BB_CLAUDE_CODE_EXECUTABLE] | all(test("/(claude|pi|agy)$") | not))
  ' "$env" >/dev/null || fail "the bb env is wrong: $(jq -c 'del(.env.OPENAI_API_KEY)' "$env")"
}

# Four whole-tree chezmoi managed walks: per-tree subprocess scans that exceed
# the fast budget share, so they run in the full suite only.
# bats test_tags=slow
@test "moved configs land on their XDG targets and legacy names stay symlinks only with their toolchain" {
  local on='{"toolchains":{"ai":true,"claude":true,"pi":true,"agy":true,"paseo":true,"bb":true}}'
  local off='{"toolchains":{"ai":true,"claude":true,"pi":true,"agy":false,"paseo":false,"bb":false}}'
  local path targets files links

  targets="$(managed_targets "$on")" || fail "chezmoi managed failed: $targets"
  for path in .paseo .bb .gemini; do
    grep -qxF "$path" <<<"$targets" || fail "an app host does not manage the $path symlink"
  done
  for path in .config/gemini/AGENTS.md .config/gemini/config/hooks.json \
    .local/share/paseo/config.json .local/share/bb/config.json .local/share/bb/env.json; do
    grep -qxF "$path" <<<"$targets" || fail "the target state does not carry $path"
  done

  # The legacy names are compatibility symlinks, never a second copy of the file.
  links="$(managed_targets "$on" --include=symlinks)" || fail "chezmoi managed --include=symlinks failed: $links"
  files="$(managed_targets "$on" --include=files)" || fail "chezmoi managed --include=files failed: $files"
  for path in .paseo .bb .gemini; do
    grep -qxF "$path" <<<"$links" || fail "the target state does not make $path a symlink"
    if grep -qxF "$path" <<<"$files"; then
      fail "$path is a managed file target; it must be the symlink into the XDG tree"
    fi
  done

  targets="$(managed_targets "$off")" || fail "chezmoi managed failed on an app-less host: $targets"
  for path in .paseo .bb .gemini .local/share/paseo .local/share/bb .config/gemini; do
    if grep -qxF "$path" <<<"$targets"; then
      fail "a host without the toolchain still manages $path"
    fi
  done
}

# bats test_tags=slow
@test "the control-app exports name the XDG data dir only where that app is on" {
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/control-apps.sh.tmpl"
  local out="$BATS_TEST_TMPDIR/control-apps.sh"

  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":true,"bb":true}}'
  sh -n "$out" || fail "the control-app exports are not valid shell"
  grep -qxF 'export PASEO_HOME="${PASEO_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/paseo}"' "$out" \
    || fail "PASEO_HOME does not name the XDG data dir: $(cat "$out")"
  grep -qxF 'export BB_DATA_DIR="${BB_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/bb}"' "$out" \
    || fail "BB_DATA_DIR does not name the XDG data dir: $(cat "$out")"

  # Each export follows its own toolchain: a host with one app exports one var.
  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":true,"bb":false}}'
  grep -q '^export PASEO_HOME=' "$out" || fail "a paseo host lost PASEO_HOME"
  ! grep -q '^export BB_DATA_DIR=' "$out" || fail "a host without bb exported BB_DATA_DIR"
  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":false,"bb":true}}'
  grep -q '^export BB_DATA_DIR=' "$out" || fail "a bb host lost BB_DATA_DIR"
  ! grep -q '^export PASEO_HOME=' "$out" || fail "a host without paseo exported PASEO_HOME"

  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":false,"bb":false}}'
  [ ! -s "$out" ] || fail "a host with neither app renders a file: $(cat "$out")"
}
