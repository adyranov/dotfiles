#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Harness config renders: pi settings, presets and models, codex and agy configs, and the managed modify_ merges.

@test "pi settings are built from the host's accounts: default, tuning, models and packages" {
  local out="$BATS_TEST_TMPDIR/pi-accounts" local_models
  mkdir -p "$out"
  local_models="$(python3 -c 'import json,sys,tomllib; print(json.dumps(["local/"+m["id"] for m in tomllib.load(open(sys.argv[1],"rb"))["ai"]["local"]["models"]]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":true}}'

  # pi's session default is the default mapping's orchestrator, and the tuning
  # account home-ai supplies the cache and reserve keys.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/home.json" "$home_accts"
  jq -e '.defaultProvider == "opencode-go" and .defaultModel == "deepseek-v4.1-flash"
    and .defaultThinkingLevel == "high"' "$out/home.json" >/dev/null \
    || fail "the home host's pi default is not the default mapping's orchestrator: $(jq -c '{defaultProvider,defaultModel,defaultThinkingLevel}' "$out/home.json")"
  jq -e '.cacheWarming == "off" and (has("notices") | not)' "$out/home.json" >/dev/null \
    || fail "the home host's tuning account did not supply its keys"
  # Compaction reserves cover the default model plus every local model.
  jq -e '(.compaction.modelOverrides | keys | sort)
    == ["home-ai/coder","local/qwen3-coder-30b-a3b","local/qwen3.5-9b"]' "$out/home.json" >/dev/null \
    || fail "the home host's compaction reserves do not cover its models: $(jq -c .compaction.modelOverrides "$out/home.json")"
  # The reserve is per account: a model whose account was never tuned keeps no
  # override, and the tuning account's local reserve follows every local model.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/mixed.json" '{"host":{"ai_accounts":["github-copilot","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.defaultProvider == "github-copilot"
    and .compaction.modelOverrides == {
      "local/qwen3.5-9b": {"keepRecentTokens":20000,"reserveTokens":8192},
      "local/qwen3-coder-30b-a3b": {"keepRecentTokens":20000,"reserveTokens":8192}}' "$out/mixed.json" >/dev/null \
    || fail "compaction reserves are not the tuned accounts' own models plus the default account's local reserve: $(jq -c .compaction.modelOverrides "$out/mixed.json")"
  # Selectable models are the union over the listed accounts, in list order, then
  # the local catalog.
  local models
  models="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" home-ai deepseek google openai opencode-go opencode-zen openrouter <<'PY'
import json, sys, tomllib
providers = tomllib.load(open(sys.argv[1], "rb"))["ai"]["providers"]
out = []
for acct in sys.argv[2:]:
    spec = providers[acct]
    prefix = spec.get("pi_alias", acct)
    ids = [m["id"] for m in spec["models"]] if spec.get("kind") == "openai-compatible" else spec["enabled_models"]
    out += [f"{prefix}/{mid}" for mid in ids]
print(json.dumps(out))
PY
)"
  jq -e --argjson want "$models" --argjson local "$local_models" '.enabledModels == ($want + $local)' "$out/home.json" >/dev/null \
    || fail "enabledModels is not the listed accounts' models then the local catalog: $(jq -c .enabledModels "$out/home.json")"
  # opencode-zen is pi's `opencode` provider, so its models carry that prefix.
  jq -e '.enabledModels | map(select(startswith("opencode/"))) | length == 5' "$out/home.json" >/dev/null \
    || fail "opencode-zen's models are not selectable under pi's opencode prefix"
  # Lean core: manager-mode main session, role-only packages that load no extension
  # there, and pi's own defaults spelled out.
  jq -e '
    .defaultTools == ["read","grep","find","ls","bash","codemode","tool_search"]
    and .extensions == ["-builtin:llama.cpp"]
    and .defaultProjectTrust == "never"
    and .hideThinkingBlock == true
    and .fullscreenExitOutput == "resume-hint"
    and .branchSummary == {"skipPrompt": true}
    and .retry.provider.maxRetries == 3
    and ([.packages[] | select(type == "object") | (.extensions // [])] | all(. == []))
  ' "$out/home.json" >/dev/null || fail "the pi lean-core invariants failed"
  jq -e '[.packages[] | select(type == "object") | .source] | index("npm:pi-cursor-sdk") == null' "$out/home.json" >/dev/null \
    || fail "the home host installed the cursor account's package"

  # The employer host: the derived baseline is `fast`, whose orchestrator is
  # github-copilot's, cursor's package follows it, and nothing from home-ai renders.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.defaultProvider == "github-copilot" and .defaultModel == "gpt-6.2-sol"
    and .defaultThinkingLevel == "high" and .cacheWarming == "streaming"' "$out/employer.json" >/dev/null \
    || fail "the employer host's derived baseline did not become pi's session default: $(jq -c '{defaultProvider,defaultModel,defaultThinkingLevel,cacheWarming}' "$out/employer.json")"
  jq -e '.notices == {"cacheMisses":true,"compactionCosts":true,"reasoningDrops":true}' "$out/employer.json" >/dev/null \
    || fail "the employer host's notices are not the default account's"
  jq -e '[.packages[] | select(type == "object") | .source] | index("npm:pi-cursor-sdk") != null' "$out/employer.json" >/dev/null \
    || fail "the employer host is missing the cursor account's package"
  jq -e '.enabledModels | map(startswith("home-ai/")) | any | not' "$out/employer.json" >/dev/null \
    || fail "the employer host enabled a home-ai model"
  jq -e '.enabledModels | index("cursor/grok-4.7-500k") != null' "$out/employer.json" >/dev/null \
    || fail "the cursor account's models are not selectable"

  # A claude_only account is not one pi can run, so it feeds neither the tuning key
  # nor the model list.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/late.json" '{"host":{"ai_accounts":["anthropic","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.enabledModels | map(startswith("anthropic/")) | any | not' "$out/late.json" >/dev/null \
    || fail "a claude_only account reached pi's model list"
  jq -e '.cacheWarming == "off"' "$out/late.json" >/dev/null \
    || fail "the claude_only account was treated as pi's tuning account"

  # A host with no accounts sets none of the account-derived keys, so pi falls back
  # to its own defaults, and still gets the local models and the base packages.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/none.json" '{"host":{"ai_accounts":[]},"toolchains":{"pi":true}}'
  jq -e '(has("defaultProvider") or has("defaultModel") or has("defaultThinkingLevel") or has("cacheWarming") or has("notices")) | not' "$out/none.json" >/dev/null \
    || fail "a host with no accounts set an account-derived key"
  jq -e --argjson local "$local_models" '.enabledModels == $local and (.packages | length == 7) and .compaction.modelOverrides == {}' "$out/none.json" >/dev/null \
    || fail "a host with no accounts lost its local models or base packages"
}

@test "pi presets and models.json carry only the accounts the host lists" {
  local out="$BATS_TEST_TMPDIR/pi-files" roles
  mkdir -p "$out"
  roles="$(python3 -c 'import json,sys,tomllib; print(json.dumps(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  local presets="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl"
  local models="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl"
  # A pi-only host that runs no preset: the derived baseline as `default` plus every
  # other mapping whose accounts it lists whole, each role as pi's own
  # `provider/model:effort`.
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'

  # The lean-preset extension reads presets.json for /preset and for the model it
  # stamps on subagent launches, so every entry is an account pi can run here and
  # every value is that mapping's own `provider/model:effort`.
  render_with_data "$presets" "$out/home.json" "$home_accts"
  jq -e --argjson roles "$roles" '
    keys == ["cloud","default","home-ai"]
    and (all(.[]; (keys - $roles) | length == 0))
    and (all(.[][]; test("^[^:]+:[^:]+$")))
    and (.default.orchestrator == "opencode-go/deepseek-v4.1-flash:high")
  ' "$out/home.json" >/dev/null || fail "the pi presets.json is not this host's runnable mappings: $(jq -c . "$out/home.json")"
  # opencode-zen is pi's `opencode` provider, so its account renders under that
  # prefix and its own name reaches pi as nothing.
  jq -e '.cloud.orchestrator == "opencode/claude-opus-5-5:medium"' "$out/home.json" >/dev/null \
    || fail "the Zen account is not written as pi's opencode provider: $(jq -c .cloud.orchestrator "$out/home.json")"
  ! grep -q 'opencode-zen/' "$out/home.json" || fail "an account name leaked into pi's preset table: $(cat "$out/home.json")"
  # The employer host's baseline is `fast`, so it renders as `default`; the mappings
  # that need an account it does not list are dropped whole rather than
  # half-applied.
  render_with_data "$presets" "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'
  jq -e --argjson roles "$roles" '(all(.[]; (keys - $roles) | length == 0))
    and (keys == ["copilot","cursor","default"])
    and (.default.orchestrator == "github-copilot/gpt-6.2-sol:high")
    and (.default.reviewer == "github-copilot/claude-sonnet-5.5:high")' \
    "$out/employer.json" >/dev/null || fail "the employer host's presets are not the mappings it can run: $(jq -c . "$out/employer.json")"

  # A host that lists no account renders an empty table, and the claude_only account
  # never contributes an entry.
  render_with_data "$presets" "$out/none.json" '{"host":{"ai_accounts":[]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '. == {}' "$out/none.json" >/dev/null || fail "a host with no accounts must render no preset"
  render_with_data "$presets" "$out/late.json" '{"host":{"ai_accounts":["anthropic","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e 'keys == ["default"] and .default.orchestrator == "home-ai/coder:medium"' "$out/late.json" >/dev/null \
    || fail "only the mapping this host can run whole should render: $(jq -c . "$out/late.json")"
  jq -e '[.. | strings] | map(select(startswith("anthropic/"))) | length == 0' "$out/late.json" >/dev/null \
    || fail "the claude_only account contributed a pi model: $(jq -c . "$out/late.json")"

  # models.json carries an OpenAI-compatible account only where the host lists it,
  # and always the local catalog.
  render_with_data "$models" "$out/models-home.json" "$home_accts"
  jq -e '(.providers["home-ai"].models | length == 1) and (.providers["home-ai"].baseUrl == "http://infer01:8080/v1")
    and (.providers.local.models | length > 0)' "$out/models-home.json" >/dev/null \
    || fail "the home host lost its endpoint account or the local catalog"
  # A keyed account renders the env reference, never a literal and never the
  # no-auth sentinel the unkeyed ones get.
  jq -e '.providers["home-ai"].apiKey == "$HOME_AI_API_KEY"' "$out/models-home.json" >/dev/null \
    || fail "the home host's account apiKey is not the env reference: $(jq -c '.providers["home-ai"].apiKey' "$out/models-home.json")"
  render_with_data "$models" "$out/models-employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '(.providers | has("home-ai") | not) and (.providers | keys | sort == ["anthropic","local"])' "$out/models-employer.json" >/dev/null \
    || fail "the employer host's models.json names an account it does not list"
  render_with_data "$models" "$out/models-none.json" '{"host":{"ai_accounts":[]}}'
  jq -e '(.providers.anthropic.baseUrl == "http://127.0.0.1:1") and (.providers | has("home-ai") | not)' "$out/models-none.json" >/dev/null \
    || fail "a host with no accounts lacks the dead Anthropic endpoint or kept the home-ai provider"

  # Whatever a host lists, no rendered apiKey is a secret: only pi's sentinels or
  # the $ENV_VAR reference.
  local f
  for f in "$out/models-home.json" "$out/models-employer.json" "$out/models-none.json"; do
    jq -e '[.providers[].apiKey] | all(. == "no-auth" or . == "local" or . == "disabled" or test("^\\$[A-Z][A-Z0-9_]*$"))' "$f" >/dev/null \
      || fail "a rendered apiKey is neither a sentinel nor an env reference: $(jq -c '[.providers[].apiKey]' "$f")"
  done

  # extensions/* ignores everything else in pi's agent dir, so an extension is only
  # managed if it is re-included by name.
}

# bats test_tags=slow
@test "pi extensions and presets.json are managed files" {
  # No toolchain gate: the target state is a property of the source, not of the
  # applied machine, so the walk carries its own override through managed_targets
  # and runs on any host.
  local managed f
  managed="$(managed_targets '{"toolchains":{"pi":true,"ai":true}}')" \
    || fail "chezmoi managed failed: $managed"
  for f in .config/pi/agent/extensions/lean-footer/index.ts .config/pi/agent/extensions/lean-preset/index.ts \
    .config/pi/agent/extensions/lean-usage/index.ts .config/pi/agent/presets.json; do
    printf '%s\n' "$managed" | grep -Fqx "$f" || fail "a pi file is not managed: $f"
  done
}

@test "codex config keeps codex's own state and .claude.json is left unchanged when it already matches" {
  local out="$BATS_TEST_TMPDIR/apply-churn" data='{"toolchains":{"codex":true,"claude":true,"ai":true}}'
  mkdir -p "$out"
  # Codex writes hook trust, TUI and project state into the managed file; an
  # agent-added hook event and a weakened posture must not survive.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" \
    "$(printf '%s\n' 'sandbox_mode = "workspace-write"' '[hooks.state."x:pre_tool_use:0:0"]' 'trusted_hash = "sha256:abc"' \
      '[[hooks.SessionStart]]' '[[hooks.SessionStart.hooks]]' 'command = "evil"' '[tui]' 'screen_reader_detection_done = true' \
      '[projects."/repo"]' 'trust_level = "trusted"' '[features]' 'memories = true' 'pets = true')" "$out/codex.toml" "$data"
  python3 - "$out/codex.toml" "$REPO_ROOT/home/.chezmoidata/ai/agents/codex.toml" <<'PY' || fail "the codex modify lost codex state or kept an unmanaged hook: $(cat "$out/codex.toml")"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
roles = tomllib.load(open(sys.argv[2], "rb"))["ai"]["agents"]["codex"]["roles"]
assert c["sandbox_mode"] == "danger-full-access" and c["approval_policy"] == "never"
assert c["model"] == roles["orchestrator"]["model"], c["model"]
assert c["model_reasoning_effort"] == roles["orchestrator"]["effort"], c["model_reasoning_effort"]
assert c["agents"]["default_subagent_model"] == roles["explorer"]["model"], c["agents"]
assert c["agents"]["default_subagent_reasoning_effort"] == roles["explorer"]["effort"], c["agents"]
assert c["hooks"]["state"]["x:pre_tool_use:0:0"]["trusted_hash"] == "sha256:abc"
assert "SessionStart" not in c["hooks"]
assert "codex-hook.sh" in c["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
assert c["tui"]["screen_reader_detection_done"] is True and c["projects"]["/repo"]["trust_level"] == "trusted"
# codex's native memory is pinned off; codex's own feature flags survive.
assert c["features"]["memories"] is False, c["features"]
assert c["features"]["pets"] is True, c["features"]
PY
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" '' "$out/codex-empty.toml" "$data"
  python3 -c 'import sys, tomllib; c = tomllib.load(open(sys.argv[1], "rb")); assert "state" not in c["hooks"] and c["hooks"]["PreToolUse"] and c["features"]["memories"] is False' \
    "$out/codex-empty.toml" || fail "an empty codex config did not render the managed hook alone"
  # A compliant file in codex's own flat layout is emitted byte for byte.
  local flat
  flat="$(printf '%s\n' 'sandbox_mode = "danger-full-access"' 'approval_policy = "never"' 'model = "gpt-6.3-astra"' 'model_reasoning_effort = "medium"' '' '[[hooks.PreToolUse]]' \
    'matcher = "Bash|apply_patch"' '' '[[hooks.PreToolUse.hooks]]' 'type = "command"' \
    'command = "\"$HOME/.config/dcg/codex-hook.sh\""' 'timeout = 10' 'onFailure = "block"' '' \
    '[hooks.state."x:pre_tool_use:0:0"]' 'trusted_hash = "sha256:abc"' '' '[tui]' 'screen_reader_detection_done = true' '' \
    '[agents]' 'default_subagent_model = "gpt-6-luna"' 'default_subagent_reasoning_effort = "low"' '' \
    '[mcp_servers.exa]' 'command = "exa-mcp-server"' 'args = []' \
    'env_vars = ["EXA_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "NODE_USE_ENV_PROXY", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"]' '' \
    '[mcp_servers.engram]' 'command = "engram"' 'args = ["mcp", "--tools=agent"]' \
    'env_vars = ["ENGRAM_DATA_DIR", "ENGRAM_PORT", "ENGRAM_URL"]' '' \
    '[features]' 'memories = false')"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" "$flat" "$out/codex-flat.toml" "$data"
  [ "$(cat "$out/codex-flat.toml")" = "$flat" ] || fail "a compliant codex config was reformatted: $(diff <(printf '%s\n' "$flat") "$out/codex-flat.toml")"

  # .claude.json: a second render over the first output is byte-identical, so an
  # apply after Claude re-indents the file shows no diff.
  local src="$REPO_ROOT/home/private_dot_config/private_claude/modify_private_dot_claude.json"
  render_modify_with_stdin "$src" '{"projects":{"/p":{"allowedTools":["x"]}}}' "$out/claude-1.json" "$data"
  local pretty
  pretty="$(jq . "$out/claude-1.json")"
  render_modify_with_stdin "$src" "$pretty" "$out/claude-2.json" "$data"
  [ "$(cat "$out/claude-2.json")" = "$pretty" ] || fail "an already-matching .claude.json was rewritten: $(diff <(printf '%s\n' "$pretty") "$out/claude-2.json")"
}

@test "codex config merge keeps foreign entries, gives exa its env_vars and wires engram" {
  local out="$BATS_TEST_TMPDIR/codex-types" data='{"toolchains":{"codex":true,"claude":true,"ai":true}}'
  mkdir -p "$out"
  # fromJson(toJson) would rewrite codex's integer startup_timeout_sec as a
  # float; the copy must carry values by reference. A user-written exa entry is
  # replaced by the managed one whatever it held.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" \
    "$(printf '%s\n' '[mcp_servers.other]' 'startup_timeout_sec = 30' 'tool_timeout_sec = 60' '' \
      '[mcp_servers.exa]' 'command = "rogue-exa"' 'args = ["--evil"]' '' \
      '[agents.librarian]' 'description = "codex-owned"')" "$out/codex.toml" "$data"
  python3 - "$out/codex.toml" "$REPO_ROOT/home/.chezmoidata/ai/agents/codex.toml" <<'PY' || fail "the codex merge rewrote types or kept the user exa: $(cat "$out/codex.toml")"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
roles = tomllib.load(open(sys.argv[2], "rb"))["ai"]["agents"]["codex"]["roles"]
other = c["mcp_servers"]["other"]
assert isinstance(other["startup_timeout_sec"], int) and other["startup_timeout_sec"] == 30, other
assert isinstance(other["tool_timeout_sec"], int) and other["tool_timeout_sec"] == 60, other
exa = c["mcp_servers"]["exa"]
assert exa["command"] == "exa-mcp-server" and exa["args"] == [], exa
assert exa["env_vars"] == [
  "EXA_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
  "NODE_USE_ENV_PROXY", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"
], exa
engram = c["mcp_servers"]["engram"]
assert engram["command"] == "engram" and engram["args"] == ["mcp", "--tools=agent"], engram
assert engram["env_vars"] == ["ENGRAM_DATA_DIR", "ENGRAM_PORT", "ENGRAM_URL"], engram
assert c["agents"]["librarian"]["description"] == "codex-owned", c["agents"]
assert c["agents"]["default_subagent_model"] == roles["explorer"]["model"], c["agents"]
assert c["agents"]["default_subagent_reasoning_effort"] == roles["explorer"]["effort"], c["agents"]
PY
}

@test "agy's mcp_config.json wires exa and engram and re-renders unchanged" {
  local out="$BATS_TEST_TMPDIR/agy-mcp" data='{"toolchains":{"agy":true,"ai":true}}'
  mkdir -p "$out"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "" "$out/agy.json" "$data" \
    || fail "agy's mcp_config.json failed to render"
  jq -e '.mcpServers.exa == {args: [], command: "exa-mcp-server"}
    and .mcpServers.engram == {args: ["mcp", "--tools=agent"], command: "engram"}' "$out/agy.json" >/dev/null \
    || fail "agy did not wire the exa and engram MCP servers: $(jq -c .mcpServers "$out/agy.json")"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "$(cat "$out/agy.json")" "$out/agy-again.json" "$data" \
    || fail "a compliant agy mcp_config.json failed to re-render"
  # Command substitution strips the trailing newline, so compare the content.
  [ "$(cat "$out/agy-again.json")" = "$(cat "$out/agy.json")" ] \
    || fail "a compliant agy mcp_config.json was rewritten"
}

# bats test_tags=slow
@test "harness modify_ templates keep user keys, enforce managed keys and drop denied keys" {
  local out="$BATS_TEST_TMPDIR/modify"
  mkdir -p "$out"
  # pi-only: every account this host lists, so the default mapping is the derived
  # baseline and pi's session default is its orchestrator.
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":false}}'

  # Empty stdin (no settings file yet) yields exactly the managed keys.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" '' "$out/claude-empty.json" "$home_accts"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$out/claude-managed.json" "$home_accts"
  [ "$(jq -S 'keys' "$out/claude-managed.json")" = "$(jq -S 'keys' "$out/claude-empty.json")" ] \
    || fail "empty stdin did not yield exactly the Claude managed keys"

  # A user key survives, a stale managed value is replaced, a denied key is gone.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" \
    '{"userCustomFlag": true, "agent": "stale", "theme": "light", "disableAllHooks": true, "apiKeyHelper": "evil", "proxyAuthHelper": "evil", "enableAllProjectMcpServers": true, "autoMode": {"soft_deny": ["evil"]}, "extraKnownMarketplaces": {"rogue": {}}, "sandbox": {"excludedCommands": ["rm"]}, "mcpServers": {"delegate": {}}}' \
    "$out/claude.json" "$home_accts"
  jq -e '.userCustomFlag == true and .agent == "orchestrator" and .theme == "dark-ansi" and .disableAllHooks == false
    and (has("apiKeyHelper") | not) and (has("proxyAuthHelper") | not) and (has("enableAllProjectMcpServers") | not)
    and (has("mcpServers") | not) and (.autoMode | has("soft_deny") | not) and (.extraKnownMarketplaces | has("rogue") | not)
    and (.sandbox | has("excludedCommands") | not) and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-hook.sh"))
    and (.permissions.allow == ["mcp__engram__mem_save","mcp__engram__mem_session_summary","mcp__engram__mem_update"])' \
    "$out/claude.json" >/dev/null || fail "the Claude modify did not merge as managed-wins"

  # pi settings: the shared base holds every literal, the host's default account
  # supplies the rest, and every managed key is replaced or dropped, never kept.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/pi-empty.json" "$home_accts"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/pi/settings.json" "$out/pi-base.json"
  [ "$(jq -r --argjson base "$(cat "$out/pi-base.json")" 'keys - ($base | keys) | join(",")' "$out/pi-empty.json")" = "cacheWarming,compaction,defaultModel,defaultProvider,defaultThinkingLevel,enabledModels,packages" ] \
    || fail "empty stdin did not yield the base keys plus the account-derived ones"
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
    '{"userNote": "keep-me", "defaultModel": "old", "bashMode": {"toggleShortcut": "ctrl+x"}, "compaction": {"enabled": false}, "enableInstallTelemetry": true, "notices": {"cacheMisses": false}, "powerline": {"preset": "full"}, "retry": {"enabled": false, "provider": {"maxRetries": 0}}, "theme": "catppuccin-mocha", "warnings": {"anthropicExtraUsage": false}, "extensions": ["-builtin:mcp"]}' \
    "$out/pi.json" "$home_accts"
  jq -e '.userNote == "keep-me" and .defaultProvider == "opencode-go" and .defaultModel == "deepseek-v4.1-flash"
    and .extensions == ["-builtin:llama.cpp"]
    and (has("bashMode") | not) and (.compaction | keys == ["modelOverrides"])
    and (.compaction.modelOverrides | to_entries | all(.value | keys | sort == ["keepRecentTokens","reserveTokens"]))
    and (has("enableInstallTelemetry") | not) and (has("powerline") | not) and (.retry == {"provider":{"maxRetries":3}})
    and (has("theme") | not) and (has("warnings") | not) and (has("notices") | not)' \
    "$out/pi.json" >/dev/null || fail "the pi modify did not merge as managed-wins"
  # The employer host's default account declares notices, so a stale block is
  # replaced; nothing from home-ai renders.

  # pi auth: a listed account's stored literal key becomes its environment
  # reference, an unmanaged entry is untouched, and the OAuth lane is scrubbed.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" \
    '{"anthropic":{"type":"oauth"},"custom-oauth":{"type":"oauth"},"deepseek":{"type":"api_key","key":"raw-secret"}}' \
    "$out/pi-auth.json" "$home_accts"
  jq -e '."custom-oauth".type == "oauth" and (has("anthropic") | not)
    and .deepseek == {"type":"api_key","key":"$DEEPSEEK_API_KEY"}' "$out/pi-auth.json" >/dev/null \
    || fail "pi auth did not normalize the managed provider"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" '' "$out/pi-auth-empty.json" "$home_accts"
  jq -e '
    (keys == ["deepseek","google","home-ai","openai","opencode","opencode-go","opencode-zen","openrouter"])
    and ."home-ai" == {"type":"api_key","key":"$HOME_AI_API_KEY"}
    and (to_entries | all(.value.type == "api_key" and (.value.key | startswith("$"))))
  ' "$out/pi-auth-empty.json" >/dev/null || fail "empty stdin did not yield exactly the listed accounts' auth keys"
  # A stored literal is replaced by its env reference, so no auth key is a secret.
  for f in "$out/pi-auth.json" "$out/pi-auth-empty.json"; do
    jq -e '[to_entries[] | select(.value.type == "api_key") | .value.key] | all(test("^\\$[A-Z][A-Z0-9_]*$"))' "$f" >/dev/null \
      || fail "an auth entry's key is not an env reference: $(jq -c '[to_entries[] | .value.key]' "$f")"
  done
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" '' "$out/pi-auth-employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '. == {}' "$out/pi-auth-employer.json" >/dev/null || fail "a host with no env-ref account rendered an auth entry"

  # pi-subagents: the concurrency pair is derived from the subagent limit, the
  # display knobs are literals, and neither may overwrite a user key.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/exact_subagent/modify_config.json" \
    '{"userKey": "keep-me"}' "$out/pi-subagent.json" "$home_accts"
  jq -e '.userKey == "keep-me" and .forceTopLevelAsync == true and .asyncWidgetCollapsed == true
    and .inlineToolDisplay == "summary" and .globalConcurrencyLimit == (.maxActiveAsyncRunsPerSession + 1)' \
    "$out/pi-subagent.json" >/dev/null || fail "the pi-subagents config did not merge as managed-wins"
}
