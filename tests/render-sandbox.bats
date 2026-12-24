#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Sandbox renders: the nono profile chain, DCG guardrails, Claude's sandbox and the network floor.
# bats test_tags=slow
@test "the managed Claude settings and the read-only DCG copy hold the same keys" {
  local out="$BATS_TEST_TMPDIR/claude-managed"
  mkdir -p "$out"
  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" "$out/settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$out/dcg-settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/dcg-managed.json"

  jq -e '.agent == "orchestrator" and .disableAllHooks == false and (.hooks.PreToolUse | length > 0)
    and (.fallbackModel | type == "array") and (has("mcpServers") | not)' "$out/settings.json" >/dev/null \
    || fail "the managed Claude settings lost a key: $(cat "$out/settings.json")"
  # Per-role routing lives in the agent files; a global subagent model there
  # would flatten explorer/researcher onto the orchestrator's model.
  ! jq -e '.env | has("CLAUDE_CODE_SUBAGENT_MODEL")' "$out/settings.json" >/dev/null \
    || fail "the managed settings set a global subagent model over the per-role routing"
  [ "$(jq -S 'keys' "$out/settings.json")" = "$(jq -S 'keys' "$out/dcg-settings.json")" ] \
    || fail "the DCG Claude copy does not hold the managed keys"
  # The manifest is that copy plus the two keys the launcher reads itself, so
  # stripping them must give the copy back: a lost key blinds the drift check.
  jq -e --slurpfile s "$out/dcg-settings.json" '
    has("forbiddenKeys") and has("mcpServers") and (del(.forbiddenKeys, .mcpServers) == $s[0])' \
    "$out/dcg-managed.json" >/dev/null \
    || fail "the DCG manifest is not the read-only copy plus the launcher's keys"

  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/modify_private_dot_claude.json" "$out/dot-claude.json"
  jq -e '.mcpServers.engram.command == "engram" and .mcpServers.exa.command == "exa-mcp-server"
    and (.mcpServers | has("delegate") | not)' "$out/dot-claude.json" >/dev/null \
    || fail "the .claude.json overlay lost an MCP server"
  # A project key is a filesystem path, so it reaches the document as an escaped JSON
  # pointer (~1 for each `/`, ~0 for each `~`): its grants are still cleared, its other
  # keys and the OAuth account survive.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/private_claude/modify_private_dot_claude.json" \
    '{"oauthAccount": {"emailAddress": "a@b"}, "projects": {"/w/~/repo": {"allowedTools": ["Bash(rm:*)"], "spinnerTipsEnabled": false}}}' \
    "$out/dot-claude-project.json"
  jq -e '.oauthAccount.emailAddress == "a@b"
    and .projects["/w/~/repo"] == {allowedTools: [], enabledMcpjsonServers: [], mcpServers: {}, spinnerTipsEnabled: false}' \
    "$out/dot-claude-project.json" >/dev/null \
    || fail "the .claude.json overlay missed a project key that is a path: $(cat "$out/dot-claude-project.json")"
}

@test "the claude guardrail manifest expects Paseo's own status hooks only with the paseo toolchain" {
  local out="$BATS_TEST_TMPDIR/claude-managed.json" src="$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl"
  local host='"host":{"distro":{"family":"darwin","id":"darwin"}}'
  render_with_data "$src" "$out" "{\"toolchains\":{\"ai\":true,\"claude\":true,\"paseo\":true},$host}"
  # The exact entries Paseo 0.20 writes into settings.json; the launcher compares
  # hooks for equality, so these strings must match what Paseo writes byte for byte.
  jq -e '
    def paseo($e): [{"matcher": "", "hooks": [{"type": "command", "timeout": 10,
      "command": ("if [ -n \"$PASEO_TERMINAL_ID\" ]; then \"${PASEO_HOOK_CLI:-paseo}\" hooks claude " + $e + "; fi")}]}];
    .hooks == {
      "PreToolUse": .hooks.PreToolUse,
      "UserPromptSubmit": paseo("UserPromptSubmit"), "Stop": paseo("Stop"), "StopFailure": paseo("StopFailure"),
      "SessionEnd": paseo("SessionEnd"), "Notification": paseo("Notification")
    } and (.hooks.PreToolUse[0].hooks[0].command | contains("claude-hook.sh"))
  ' "$out" >/dev/null || fail "the manifest does not expect Paseo's exact hooks: $(jq -c .hooks "$out")"
  render_with_data "$src" "$out" "{\"toolchains\":{\"ai\":true,\"claude\":true,\"paseo\":false},$host}"
  jq -e '.hooks | keys == ["PreToolUse"]' "$out" >/dev/null \
    || fail "a Paseo-less host expects hooks beyond the DCG guard: $(jq -c '.hooks | keys' "$out")"
}

# bats test_tags=slow
@test "the shared agent-base and agent-network profiles render the floor every harness extends" {
  local out data="$BATS_TEST_TMPDIR/nono-host.json"
  # The largest host fixture in the suite, so it lives in a file the render reads
  # with --override-data-file.
  cat >"$data" <<'JSON'
{
  "host": {
    "arch": "amd64",
    "distro": {"family": "darwin", "id": "darwin", "layers": ["darwin", "macports"]},
    "ai_accounts": ["home-ai", "deepseek", "google", "openai", "opencode-go", "opencode-zen", "openrouter"]
  }
}
JSON
  out="$BATS_TEST_TMPDIR/nono-agent-base.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-base.json.tmpl" "$out" "$data"
  jq -e '
    .meta.name == "agent-base"
    and ((.filesystem.read // []) | map(endswith("/.config/dcg")) | any)
    and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any)
    and ((.filesystem.read // []) | index("/opt/local") != null)
    and ((.filesystem.read_file // []) | map(endswith("/.config/worktrunk/config.toml")) | any)
    and ((.filesystem.read_file // []) | map(endswith("/.local/share/paseo/config.json")) | any)
    and ((.filesystem.unix_socket_dir // []) | map(endswith("/.local/share/ssh/agent-join")) | any)
    and ((.filesystem.deny // []) | (map(endswith("/Library/Application Support/Bitwarden CLI")) | any))
    and ((.environment.deny_vars // []) | index("*_KEY") != null and index("*SECRET*") != null
      and index("DCG_*") != null and index("BW_*") != null and index("BWS_*") != null
      and index("PROTON_PASS_*") != null and index("OP_*") != null and index("SSH_AUTH_SOCK") != null)
    # The token glob strips every *_TOKEN again; the bb bridge token is injected as a
    # credential instead, so the glob does not need a hole.
    and ((.environment.deny_vars // []) | index("*_TOKEN") != null)
    and .environment.case_insensitive_vars == true
    and (.environment.set_vars.GIT_CONFIG_NOSYSTEM == "1")
    and (.environment.set_vars.NPM_CONFIG_CACHE | contains("/.cache/agents/npm"))
    and (.environment.set_vars.PREK_HOME | contains("/.cache/agents/prek"))
    and (.environment.set_vars.UV_CACHE_DIR | contains("/.cache/agents/uv"))
    and (.environment.set_vars.MISE_CACHE_DIR | contains("/.cache/agents/mise"))
    and (.environment.set_vars.MISE_STATE_DIR | contains("/.cache/agents/mise/state"))
    and (.environment.set_vars.CARGO_HOME | contains("/.cache/agents/cargo"))
    and (.environment.set_vars.GOPATH | contains("/.cache/agents/go"))
    and (.environment.set_vars.GOMODCACHE | contains("/.cache/agents/go/pkg/mod"))
    and (.environment.set_vars.GOCACHE | contains("/.cache/agents/go/build"))
    and (.environment.set_vars.PRE_COMMIT_HOME | contains("/.cache/agents/pre-commit"))
    and (.environment.set_vars.PNPM_HOME | contains("/.cache/agents/pnpm"))
    and (.environment.set_vars.PIP_CACHE_DIR | contains("/.cache/agents/pip"))
    # The shared agent cache root the launcher pre-creates before nono starts is
    # granted, so nono never drops it.
    and ((.filesystem.allow // []) | map(endswith("/.cache/agents")) | any)
    # The shared floor carries no harness delta: the deny wall between harnesses
    # renders per harness, never here.
    and ((.filesystem.deny // []) | map(endswith("/.config/gemini") or endswith("/.config/codex")
      or endswith("/.config/pi") or endswith("/.claude")) | any | not)
  ' "$out" >/dev/null || fail "the agent-base profile invariants failed"

  out="$BATS_TEST_TMPDIR/nono-agent-network.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$out" "$data"
  jq -e '
    .meta.name == "agent-network"
    and ((.network.allow_domain // []) | index("api.github.com") != null)
    and ((.network.allow_domain // []) | index("bun.sh") != null)
    and ((.network.allow_domain // []) | index("bun.com") != null)
    # The home-ai endpoint host reaches the floor because this host
    # lists the account.
    and ((.network.allow_domain // []) | index("infer01") != null)
    # The engram daemon and the local model gateway; the control-app ports are
    # asserted with their drift check below.
    and ((.network.open_port // []) | index(7437) != null)
    and ((.network.open_port // []) | index(8321) != null)
    # CI log storage (the named Blob accounts) is deliberately not allowlisted,
    # and a multi-tenant apex stays exact: a customer-owned subdomain under one would
    # make the wildcard an exfiltration destination.
    and ((.network.allow_domain // []) | map(select(test("blob\\.core\\.windows\\.net"))) | length == 0)
    and ((.network.allow_domain // []) | map(select(test("^\\*\\.(amazonaws\\.com|googleapis\\.com|aliyuncs\\.com|cloudfront\\.net|workers\\.dev|vercel\\.app|blob\\.core\\.windows\\.net)$"))) | length == 0)
  ' "$out" >/dev/null || fail "the agent-network profile invariants failed"

  # The harness profiles render only their own deltas: no shared port, no shared
  # deny_vars, and no write grant on the read-only guard tree.
  for agent in claude pi; do
    out="$BATS_TEST_TMPDIR/nono-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" '
      .meta.name == $a
      and ((.filesystem.allow // []) | map(endswith("/.config/dcg")) | any | not)
      and ((.network // {}) | has("open_port") | not)
      and ((.environment // {}) | has("deny_vars") | not)
    ' "$out" >/dev/null || fail "the $agent harness profile carries a shared-profile key"
  done

  # Claude keeps the github and exa routes (keychain login, no anthropic route);
  # the deepseek/openrouter/opencode provider phantoms route to pi only.
  jq -e '(.network.credentials // []) | sort == ["brave","deepseek","exa","github","github_git","opencode","openrouter"]' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null
  jq -e '(.network.credentials // []) | sort == ["exa","github","github_git"]' "$BATS_TEST_TMPDIR/nono-claude.json" >/dev/null
  # The endpoint authenticates over plain http, and nono refuses a non-loopback
  # upstream that is not HTTPS, so home-ai ships no credential route at all — not
  # even on the host that lists it. pi's auth.json names $HOME_AI_API_KEY and the
  # real value reaches pi through the launcher's per-launch credential map below,
  # not through a route, until infer01 serves TLS.
  jq -e '((.network.credentials // []) | index("home-ai") == null)
    and ((.network.custom_credentials // {}) | has("home-ai") | not)' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile carries a home-ai credential route nono cannot serve"
  # No profile renders env_credentials at all: nono fails closed on a credential
  # source that is unset, so a rendered HOME_AI_API_KEY entry would break every
  # pi launch that does not export it. The launcher maps the key as a per-launch
  # --env-credential-map instead, only when the launching shell exported it.
  jq -e '(. | has("env_credentials")) | not' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile rendered an env credential: $(jq -c '.env_credentials' "$BATS_TEST_TMPDIR/nono-pi.json")"
  jq -e '(. | has("env_credentials")) | not' "$BATS_TEST_TMPDIR/nono-claude.json" >/dev/null \
    || fail "the claude profile rendered an env credential"
  jq -e '.network.custom_credentials | (.deepseek.credential_key == "env://DEEPSEEK_API_KEY")
    and (.opencode.credential_key == "env://OPENCODE_API_KEY") and (.openrouter.credential_key == "env://OPENROUTER_API_KEY")
    and (.github.credential_key == "env://GITHUB_TOKEN") and (.brave.credential_key == "env://BRAVE_SEARCH_API_KEY")
    and (.brave.env_var == "BRAVE_API_KEY") and (.brave.inject_header == "X-Subscription-Token")
    and (.brave.upstream == "https://api.search.brave.com") and (.exa.env_var == "EXA_API_KEY")
    and (.exa.inject_header == "x-api-key") and (.exa.upstream == "https://api.exa.ai")
    and (.deepseek | has("keychain") | not)' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile's credential injection is wrong"

  # An account's endpoint host reaches only the hosts that list it, and sessions
  # live in the state dir, which must be a write grant.
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" \
    "$BATS_TEST_TMPDIR/nono-network-employer.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '(.network.allow_domain // []) | index("infer01") == null' "$BATS_TEST_TMPDIR/nono-network-employer.json" >/dev/null \
    || fail "a host that does not list home-ai was granted its endpoint host"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/pi.json.tmpl" "$BATS_TEST_TMPDIR/nono-employer.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["github-copilot","cursor"]}}'
  # The exemption is additive: a host that does not list home-ai gets no key, and
  # the blanket *_KEY deny survives on every profile either way.
  jq -e '(. | has("env_credentials") | not)' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the employer pi profile rendered a home-ai key"
  jq -e --arg p "$HOME/.local/state/pi" '(.filesystem.allow // []) | index($p) != null' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the rendered pi profile filesystem.allow lacks $HOME/.local/state/pi"
  # ~/.pi-lens is a symlink, and Seatbelt matches the path as written, so the
  # grant names the target tree beside the link.
  jq -e --arg p "$HOME/.local/share/pi-lens" '(.filesystem.allow // []) | index($p) != null' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the rendered pi profile filesystem.allow lacks $HOME/.local/share/pi-lens"

  # The cursor egress hosts follow the cursor account: they reach the pi profile
  # on the host that lists the account, and no host, harness or floor that does
  # not (the main fixture above lists no cursor account).
  for f in nono-pi.json nono-claude.json nono-agent-network.json; do
    jq -e '((.network.allow_domain // []) | map(select(test("cursor"))) | length == 0)' "$BATS_TEST_TMPDIR/$f" >/dev/null \
      || fail "$f granted cursor egress without the cursor account: $(jq -c '.network.allow_domain' "$BATS_TEST_TMPDIR/$f")"
  done
  jq -e '((.network.allow_domain // []) | index("*.cursor.sh")) != null
    and ((.network.allow_domain // []) | index("api.cursor.com")) != null' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the employer pi profile lost the cursor egress hosts: $(jq -c '.network.allow_domain' "$BATS_TEST_TMPDIR/nono-employer.json")"
  jq -e '((.network.allow_domain // []) | map(select(test("cursor"))) | length == 0)' "$BATS_TEST_TMPDIR/nono-network-employer.json" >/dev/null \
    || fail "the shared floor carried the cursor account's egress hosts"
}

@test "every harness profile composes its pack with mise-dev and the shared profiles" {
  local agent pack out data='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["home-ai"]}}'
  for spec in agy:nolabs-ai/antigravity claude:nolabs-ai/claude codex:nolabs-ai/codex pi:nolabs-ai/pi; do
    agent="${spec%%:*}" pack="${spec#*:}"
    out="$BATS_TEST_TMPDIR/nono-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" --arg p "$pack" '
      .meta.name == $a
      and .extends[0] == $p
      and ((.extends | index("mise-dev")) != null)
      and ((.extends | index("agent-base")) != null)
      and ((.extends | index("agent-network")) != null)
    ' "$out" >/dev/null \
      || fail "the $agent profile does not compose $pack with the shared profiles: $(jq -c .extends "$out")"
  done

  # The harness deltas still render where they belong.
  jq -e '(.filesystem.allow // []) | map(endswith("/.config/gemini")) | any' "$BATS_TEST_TMPDIR/nono-agy.json" >/dev/null \
    || fail "the agy profile cannot write its own config root"
  jq -e '(.filesystem.allow // []) | map(endswith("/.config/codex")) | any' "$BATS_TEST_TMPDIR/nono-codex.json" >/dev/null \
    || fail "the codex profile cannot write its own config root"
  # chatgpt.com is codex's verified inference egress; ab.chatgpt.com is A/B
  # telemetry nono denies on purpose, so it must never join the allowlist.
  jq -e '((.network.allow_domain // []) | index("chatgpt.com")) != null
    and ((.network.allow_domain // []) | map(select(test("(^|\\.)ab\\.chatgpt\\.com$"))) | length == 0)' "$BATS_TEST_TMPDIR/nono-codex.json" >/dev/null \
    || fail "the codex profile egress is wrong: chatgpt.com present and ab.chatgpt.com denied expected"

  # Every agent carries a pack now, so the pull loop names all four.
  local packscript="$BATS_TEST_TMPDIR/pack-pull.sh"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_84_pull-nono-packs.sh.tmpl" "$packscript" \
    '{"host":{"type":"personal"},"toolchains":{"agy":true,"ai":true,"claude":true,"codex":true,"pi":true}}'
  grep -Fqx 'for pack in nolabs-ai/antigravity nolabs-ai/claude nolabs-ai/codex nolabs-ai/pi; do' "$packscript" \
    || fail "the pack pull loop does not name every agent's pack: $(grep 'for pack in' "$packscript")"
}

@test "harness profiles carry only their deltas over the shared profiles" {
  local agent own others out data="$BATS_TEST_TMPDIR/nono-delta-host.json"
  cat >"$data" <<'JSON'
{
  "host": {
    "arch": "arm64",
    "distro": {"family": "darwin", "id": "darwin", "layers": ["darwin", "macports"]},
    "ai_accounts": ["home-ai", "deepseek", "google", "openai", "opencode-go", "opencode-zen", "openrouter"]
  }
}
JSON
  for agent in claude pi agy codex; do
    # The harness's own config roots and every other harness's, home-relative.
    case "$agent" in
      agy) own='[".config/gemini"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/codex", ".config/pi", ".pi"]' ;;
      claude) own='[".claude", ".claude.json", ".config/claude"]'
        others='[".config/gemini", ".config/codex", ".config/pi", ".pi"]' ;;
      codex) own='[".config/codex"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/gemini", ".config/pi", ".pi"]' ;;
      pi) own='[".config/pi", ".pi"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/codex", ".config/gemini"]' ;;
    esac
    out="$BATS_TEST_TMPDIR/nono-delta-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" --argjson own "$own" --argjson others "$others" '
      .meta.name == $a
      # The deny wall: an agent never denies its own config root and always
      # denies every other harness'"'"'s.
      and ((.filesystem.deny // []) as $d
        | (all($own[]; . as $r | ($d | map(select(endswith($r))) | length) == 0)
          and all($others[]; . as $r | ($d | map(select(endswith($r))) | length) >= 1)))
      # The shared floor is not duplicated here: the shared reads, the shared
      # environment and the shared ports render in agent-base and
      # agent-network, which the extends chain resolves.
      and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any | not)
      and ((.environment // {}) | has("deny_vars") | not)
      and ((.network // {}) | has("open_port") | not)
    ' "$out" >/dev/null \
      || fail "the $agent harness profile drifts from its delta shape: $(jq -c '{fs: (.filesystem | keys), net: (.network | keys)}' "$out")"
  done
}

@test "a new agent table inherits the sandbox base and credential defaults" {
  local out="$BATS_TEST_TMPDIR/nono-probe.json"
  local data='{"ai":{"sandbox":{"agent_base":{"deny_roots":{"probe":["~/.config/probe"]}},"agents":{"probe":{}},"credentials":{"probe":{"agents":["probe"],"credential_key":"env://PROBE_KEY","env_var":"PROBE_KEY","upstream":"https://api.example.com"}}}},"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":[]}}'
  chezmoi --config "$(render_config)" --source "$REPO_ROOT" --override-data "$data" execute-template \
    <<<'{{ includeTemplate "base/ai/sandbox/render-profile" (dict "root" . "agent" "probe") }}' >"$out" \
    || fail "the probe profile failed to render"
  jq -e --arg home "$HOME" '
    .meta.name == "probe"
    # A packless agent leans on the built-in default profile, and the shared
    # floor rides in through the same extends chain every harness uses.
    and ((.extends | index("default")) != null)
    and ((.extends | index("agent-base")) != null)
    and ((.extends | index("agent-network")) != null)
    # The deny wall skips the own key of the agent and denies the known harnesses.
    and ((.filesystem.deny // []) | index($home + "/.config/probe") == null)
    and ((.filesystem.deny // []) | index($home + "/.claude") != null)
    and .network.custom_credentials.probe.credential_format == "Bearer {}"
    and .network.custom_credentials.probe.inject_header == "authorization"
  ' "$out" >/dev/null \
    || fail "a new agent table did not inherit the sandbox base: $(jq -c '{extends, filesystem, probe: .network.custom_credentials.probe}' "$out")"
}

# bats test_tags=slow
@test "the apply-time pull and mise update derive one pack list from sandbox.toml" {
  local pack="$BATS_TEST_TMPDIR/pack-agree.sh" bin="$BATS_TEST_TMPDIR/pack-bin" data_json="$BATS_TEST_TMPDIR/pack-data.json"
  local spec host want rendered pulled
  mkdir -p "$bin"
  # mise update is human-only and upgrades real tools, so stub every binary it
  # shells out to; nono records the pack and chezmoi answers with the fixture data.
  for spec in port sudo topgrade mise brew; do printf '#!/bin/sh\nexit 0\n' >"$bin/$spec"; done
  printf '#!/bin/sh\nprintf "%%s\\n" "$3"\n' >"$bin/nono"
  chmod +x "$bin"/*

  # One host with the claude toolchain and one without: the apply-time script and
  # the update task must name the same packs under the same gate.
  for spec in 'true|nolabs-ai/antigravity nolabs-ai/claude nolabs-ai/pi' 'false|nolabs-ai/antigravity nolabs-ai/pi'; do
    host="{\"host\":{\"type\":\"personal\"},\"toolchains\":{\"agy\":true,\"ai\":true,\"claude\":${spec%%|*},\"pi\":true}}"
    want="${spec#*|}"
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" --override-data "$host" data >"$data_json" \
      || fail "the fixture data did not render"
    printf '#!/bin/sh\ncat "%s"\n' "$data_json" >"$bin/chezmoi"
    chmod +x "$bin/chezmoi"
    render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_84_pull-nono-packs.sh.tmpl" "$pack" "$host"
    rendered="$(sed -n 's/^for pack in \(.*\); do$/\1/p' "$pack")"
    [ "$rendered" = "$want" ] \
      || fail "the apply-time pull loop names '$rendered', not '$want'"
    run env -u AGENT_SANDBOX -u CI PATH="$bin:$PATH" MISE_PROJECT_ROOT="$REPO_ROOT" bash "$REPO_ROOT/.mise/tasks/update"
    [ "$status" -eq 0 ] || fail "mise update failed against the fixture data: $output"
    pulled="$(printf '%s\n' "$output" | grep -E '^nolabs-ai/' | paste -sd' ' -)"
    [ "$pulled" = "$rendered" ] \
      || fail "mise update pulls '$pulled' while the apply-time loop pulls '$rendered'"
  done

  # A pin the operator sets rides on the ref `nono pull` receives, never on `pack`,
  # which the profile's `extends` resolves by name.
  python3 -c 'import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
data["ai"]["sandbox"]["agents"]["pi"]["pack_version"] = "0.0.0-test"
with open(sys.argv[2], "w") as f:
    json.dump(data, f)' "$data_json" "$data_json.pinned"
  printf '#!/bin/sh\ncat "%s"\n' "$data_json.pinned" >"$bin/chezmoi"
  run env -u AGENT_SANDBOX -u CI PATH="$bin:$PATH" MISE_PROJECT_ROOT="$REPO_ROOT" bash "$REPO_ROOT/.mise/tasks/update"
  printf '%s\n' "$output" | grep -qx 'nolabs-ai/pi@0.0.0-test' \
    || fail "a pack_version pin did not reach the pulled ref: $output"
}

# bats test_tags=slow
@test "agent-network derives every localhost port from ai/apps.toml and the catalogs" {
  local out ports local_port
  ports="$(chezmoi_data -c '[.ai.apps.paseo.port, .ai.apps.bb.port, .ai.apps.bb.host_daemon_port]')"
  local_port="$(chezmoi_data -r '.ai.local.port')"
  ! jq -e 'index(null)' <<<"$ports" >/dev/null || fail "ai/apps.toml is missing an app port: $ports"
  out="$BATS_TEST_TMPDIR/app-ports.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$out" \
    '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":[]}}'
  # Any thread may be the one driving the app, so no render subtracts a port;
  # the engram port is the literal the launcher's ENGRAM_PORT fallback carries.
  jq -e --argjson want "$ports" --argjson local "$local_port" '(.network.open_port // []) as $got
    | all($want[]; . as $p | $got | index($p) != null)
    and ($got | index($local) != null)
    and ($got | index(7437) != null)' "$out" >/dev/null \
    || fail "agent-network lost a control-app or gateway port: $(jq -c '.network.open_port' "$out"), want $ports"
  # No open_port literal survives in sandbox.toml: every port exists once, at the
  # source that serves it.
  ! grep -q '^open_port' "$REPO_ROOT/home/.chezmoidata/ai/sandbox.toml" \
    || fail "sandbox.toml still carries an open_port literal"
}

@test "the shared base grants chezmoi config, Homebrew and rustup, never the age key, on any OS" {
  local out family data
  for family in darwin:darwin linux:ubuntu; do
    data="{\"host\":{\"arch\":\"arm64\",\"distro\":{\"family\":\"${family%%:*}\",\"id\":\"${family##*:}\"},\"ai_accounts\":[]}}"
    out="$BATS_TEST_TMPDIR/shared-read-${family%%:*}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-base.json.tmpl" "$out" "$data"
    jq -e --arg home "$HOME" --arg fam "${family%%:*}" '.filesystem as $f
      | ($f.read | index("/usr/local/Homebrew") != null)
      and ($f.read | index($home + "/.local/share/rustup") != null)
      and ($f.read | index($home + "/.local/share/cargo/bin") != null)
      and (if $fam == "darwin"
        then ($f.read | index($home + "/.config/chezmoi") != null)
          and ($f.deny | index($home + "/.config/chezmoi/key.txt") != null)
        else ([$f.read[]?, $f.read_file[]?] | index($home + "/.config/chezmoi") == null) end)' "$out" >/dev/null \
      || fail "agent-base on ${family%%:*} grants the wrong shared reads: $(jq -c '.filesystem | {read, deny}' "$out")"
  done
}

# bats test_tags=slow
@test "claude managed settings and the shared network floor flatten the same egress domains" {
  # ai/claude/settings.json and agent-network each flatten the allow_domain
  # list, so only this compares them: both account lists, the floor alone and
  # the floor plus an account's endpoint host. The claude harness delta sits on
  # top of the floor in the composed profile, so it joins the comparison.
  local accounts data i=0 claude expected
  for accounts in '[]' '["home-ai","deepseek"]'; do
    i=$((i + 1))
    data="{\"host\":{\"arch\":\"arm64\",\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"},\"ai_accounts\":$accounts}}"
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$BATS_TEST_TMPDIR/domains-claude-$i.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$BATS_TEST_TMPDIR/domains-network-$i.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/claude.json.tmpl" "$BATS_TEST_TMPDIR/domains-claude-profile-$i.json" "$data"
    claude="$(jq -c '.sandbox.network.allowedDomains | sort' "$BATS_TEST_TMPDIR/domains-claude-$i.json")" \
      || fail "the claude managed settings rendered no sandbox.network.allowedDomains"
    expected="$(jq -cn --slurpfile net "$BATS_TEST_TMPDIR/domains-network-$i.json" \
      --slurpfile prof "$BATS_TEST_TMPDIR/domains-claude-profile-$i.json" \
      '($net[0].network.allow_domain + ($prof[0].network.allow_domain // [])) | unique')" \
      || fail "the shared network floor rendered no allow_domain"
    [ "$claude" = "$expected" ] \
      || fail "egress domains diverged on $accounts: $(jq -c -n --argjson a "$claude" --argjson b "$expected" '{claude_only: ($a - $b), shared_only: ($b - $a)}')"
  done
  # The endpoint host is the account's, so the floor-only render (1) lacks it and
  # the render that lists home-ai (2) carries it: neither answer is vacuous.
  jq -e '.sandbox.network.allowedDomains | index("infer01") == null' "$BATS_TEST_TMPDIR/domains-claude-1.json" >/dev/null \
    || fail "the floor-only host was granted home-ai's endpoint host"
  jq -e '.sandbox.network.allowedDomains | index("infer01") != null' "$BATS_TEST_TMPDIR/domains-claude-2.json" >/dev/null \
    || fail "a host that lists home-ai was denied its endpoint host"
}

# bats test_tags=slow
@test "the Claude desktop sandbox renders on darwin and stays off on linux" {
  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-darwin.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true and .sandbox.autoAllowBashIfSandboxed == true
    and (.sandbox.filesystem.denyRead | map(endswith("/.ssh")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/age")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/codex")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/gemini")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/Library/Keychains")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/gh/hosts.yml")) | any | not)
    and (.sandbox.network.allowedDomains | length > 10)
    and (.autoMode.environment | join(" ") | contains("nono") | not)' "$BATS_TEST_TMPDIR/claude-darwin.json" >/dev/null \
    || fail "the darwin Claude sandbox block is wrong: $(jq -c .sandbox "$BATS_TEST_TMPDIR/claude-darwin.json")"

  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-linux.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"}}}'
  jq -e '.sandbox.enabled == false and .autoMode.environment == ["$defaults"]' "$BATS_TEST_TMPDIR/claude-linux.json" >/dev/null \
    || fail "the linux Claude settings enabled the built-in sandbox"
}
