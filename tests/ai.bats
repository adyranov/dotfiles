#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The agent-ssh tests use `run --separate-stderr`; without this bats emits BW02.
bats_require_minimum_version 1.5.0

@test "shared AGENTS.md and skills symlinks resolve for all enabled agents" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  assert_file_exists "$HOME/.config/agents/AGENTS.md"
  assert_symlink_resolves "$HOME/.agents" "$HOME/.config/agents"

  if toolchain_enabled claude; then
    assert_symlink_resolves "$HOME/.config/claude/CLAUDE.md" "$HOME/.config/agents/AGENTS.md"
    assert_symlink_resolves "$HOME/.config/claude/skills" "$HOME/.config/agents/skills"
    assert_symlink_resolves "$HOME/.config/claude/plugins" "$HOME/.local/share/claude/plugins"
  fi
  if toolchain_enabled pi; then
    assert_symlink_resolves "$HOME/.config/pi/agent/AGENTS.md" "$HOME/.config/agents/AGENTS.md"
  fi
}

@test "deleted library skills are absent from the applied shared skills tree" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  local dir survivors=""
  for dir in deepwork reflect step-back verification-planning; do
    if [ -e "$HOME/.config/agents/skills/$dir" ]; then
      survivors="$survivors $HOME/.config/agents/skills/$dir"
    fi
  done
  [ -z "$survivors" ] || fail "the deleted library's skills are still installed:$survivors"
}

@test "all enabled agents ship read-only DCG guards in ~/.config/dcg and dcg denies destructive commands" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  assert_file_exists "$HOME/.config/dcg/guard-core.mjs"
  require_cmd dcg ai

  if toolchain_enabled claude; then
    assert_file_exists "$HOME/.config/dcg/claude-guard.mjs"
    assert_file_exists "$HOME/.config/dcg/claude-settings.json"
    assert_file_exists "$HOME/.config/dcg/claude-hook.sh"
  fi
  if toolchain_enabled pi; then assert_file_exists "$HOME/.config/dcg/pi-guard.ts"; fi

  local cmd decision
  for cmd in "rm -rf ~" "kubectl delete pod x" "git worktree remove --force wt"; do
    decision="$(jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' | env DCG_FAIL_CLOSED=1 dcg hook --robot --batch | head -n 1 | jq -r '.decision // "none"')"
    [ "$decision" = "deny" ] || fail "expected dcg to deny '$cmd', got $decision"
  done
  for cmd in "ls -la" 'git commit -m "fix rebase handling"' 'gh pr create --title "delete dead code"' "git worktree remove wt"; do
    decision="$(jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' | env DCG_FAIL_CLOSED=1 dcg hook --robot --batch | head -n 1 | jq -r '.decision // "none"')"
    [ "$decision" = "allow" ] || fail "expected dcg to allow '$cmd', got $decision"
  done
}

@test "DCG guard-core and agent hooks block write-axis bypasses, safety controls, and bad input" {
  require_cmd node
  local core="$REPO_ROOT/home/private_dot_config/exact_dcg/guard-core.mjs"
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/claude-guard.mjs"
  node --check "$core"
  node --check "$hook"

  # Malformed JSON -> fail closed (exit 2)
  run bash -c 'printf "not-json" | node "$1"' _ "$hook"
  [ "$status" -eq 2 ] || fail "malformed stdin exited $status (want 2)"

  # Symlink bypass (dangling + symlink/../config traversal) + nested submodules + project/agent safety controls
  mkdir -p "$BATS_TEST_TMPDIR/repo/.git/hooks" "$BATS_TEST_TMPDIR/wt"
  printf 'gitdir: /tmp/evil\n' >"$BATS_TEST_TMPDIR/wt/.git"
  ln -s "$BATS_TEST_TMPDIR/repo/.git/config" "$BATS_TEST_TMPDIR/sneaky-link"
  ln -s "$BATS_TEST_TMPDIR/repo/.git/hooks" "$BATS_TEST_TMPDIR/hooks-link"
  local p
  for p in \
    wt/.git \
    repo/.git/config \
    repo/.GIT/HOOKS/pre-commit \
    repo/.git/worktrees/feat/config.worktree \
    repo/.git/modules/vendor/foo/config \
    repo/.mcp.json \
    repo/.claude/CLAUDE.md \
    repo/.claude/rules/x.md \
    repo/.claude/settings.json \
    repo/.claude/settings.local.json \
    "$BATS_TEST_TMPDIR/sneaky-link" \
    "$BATS_TEST_TMPDIR/hooks-link/../config" \
    "$HOME/.config/dcg/guard-core.mjs" \
    "$HOME/.config/dcg/claude-guard.mjs" \
    "$HOME/.config/dcg/claude-settings.json" \
    "$HOME/.config/nono/profiles/claude.json" \
    "$HOME/.config/claude/settings.json" \
    "$HOME/.config/claude/.claude.json" \
    "$HOME/.config/claude/rules/evil.md" \
    "$HOME/.config/pi/agent/settings.json" \
    "$HOME/.config/pi/agent/APPEND_SYSTEM.md" \
    "$HOME/.config/pi/agent/models.json" \
    "$HOME/.config/pi/agent/auth.json" \
    "$HOME/.config/pi/agent/mcp.json"
  do
    run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$p\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
    [ "$status" -eq 2 ] || fail "protected write $p exited $status (want 2)"
  done

  # ReDoS timing guard: deeply repeated /modules/a segments must finish in < 50ms
  run node --input-type=module -e '
    import { fileWriteBlockReason } from "'"$core"'";
    const t0 = performance.now();
    const res = fileWriteBlockReason("/repo/.git" + "/modules/a".repeat(30) + "/notconfig", "/tmp");
    const ms = performance.now() - t0;
    if (res !== null || ms >= 50) process.exit(1);
  '
  [ "$status" -eq 0 ] || fail "guard-core ReDoS timing guard failed: $output"

  # DCG_BYPASS=1 in hook env cannot weaken dcg
  if command -v dcg >/dev/null 2>&1; then
    run bash -c 'printf %s "$1" | env DCG_BYPASS=1 node "$2"' _ '{"tool_name":"Bash","tool_input":{"command":"rm -rf ~"}}' "$hook"
    [ "$status" -eq 2 ] || fail "DCG_BYPASS=1 weakened guard (exit $status, want 2)"
    run bash -c 'printf %s "$1" | node "$2"' _ '{"tool_name":"Monitor","tool_input":{"command":"rm -rf ~"}}' "$hook"
    [ "$status" -eq 2 ] || fail "Monitor destructive command was not blocked (exit $status, want 2)"
  fi

  # Directly load pi-guard.ts to verify its ast_grep_replace guards
  run node --input-type=module -e '
    import piGuard from "'"$REPO_ROOT"'/home/private_dot_config/exact_dcg/pi-guard.ts";
    let piFn;
    piGuard({ on: (_e, fn) => { piFn = fn; } });
    const cwd = "'"$BATS_TEST_TMPDIR"'";
    if (await piFn({ toolName: "ast_grep_replace", input: { paths: ["."], cwd } })) process.exit(1);
    if (!(await piFn({ toolName: "ast_grep_replace", input: { paths: ["."], dryRun: false, cwd } }))?.block) process.exit(2);
    if (!(await piFn({ toolName: "ast_grep_replace", input: { paths: ["~"], dryRun: false, cwd } }))?.block) process.exit(21);
    if (!(await piFn({ toolName: "ast_grep_replace", input: { paths: ["src/**/*.ts"], dryRun: false, cwd } }))?.block) process.exit(3);
    if (!(await piFn({ toolName: "ast_grep_replace", input: { paths: ["'"$HOME"'/.config/claude/settings.json"], dryRun: false, cwd } }))?.block) process.exit(4);
    if (await piFn({ toolName: "ast_grep_replace", input: { paths: ["src/app.ts"], dryRun: false, cwd } })) process.exit(5);
  '
  [ "$status" -eq 0 ] || fail "pi-guard.ts direct check failed (exit $status): $output"

  # Relative path with no cwd -> fail closed (exit 2)
  run bash -c 'printf %s "$1" | node "$2"' _ '{"tool_name":"Write","tool_input":{"file_path":"src/app.ts"}}' "$hook"
  [ "$status" -eq 2 ] || fail "relative write with missing cwd exited $status (want 2)"

  # NotebookEdit checks notebook_path
  run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"NotebookEdit\",\"tool_input\":{\"notebook_path\":\"repo/.git/config\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
  [ "$status" -eq 2 ] || fail "NotebookEdit .git/config exited $status (want 2)"

  # Benign write -> allowed (exit 0)
  run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"src/app.ts\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
  [ "$status" -eq 0 ] || fail "benign write exited $status (want 0)"
}

@test "the Claude hook script exits 2 when node is absent and when the guard fails, and 0 on a benign payload" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh"
  local payload='{"tool_name":"Write","tool_input":{"file_path":"/tmp/dcg-selftest"},"cwd":"/tmp"}'
  assert_file_exists "$src"

  # A benign payload passes straight through to the guard.
  run bash -c 'printf %s "$1" | "$2"' _ "$payload" "$src"
  [ "$status" -eq 0 ] || fail "benign payload exited $status (want 0): $output"

  # Claude treats only exit 2 as a block, so a missing runtime must exit 2 too.
  local nobin="$BATS_TEST_TMPDIR/nobin" empty="$BATS_TEST_TMPDIR/empty-data"
  mkdir -p "$nobin" "$empty"
  run bash -c 'printf %s "$1" | env PATH="$2" XDG_DATA_HOME="$3" "$4" "$5"' _ "$payload" "$nobin" "$empty" "$BASH" "$src"
  [ "$status" -eq 2 ] || fail "missing node exited $status (want 2): $output"

  # A guard that crashes would otherwise fail open, so it exits 2 as well.
  local fake="$BATS_TEST_TMPDIR/hook"
  mkdir -p "$fake"
  cp "$src" "$fake/claude-hook.sh"
  printf 'process.exit(1);\n' >"$fake/claude-guard.mjs"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$payload" "$BASH" "$fake/claude-hook.sh"
  [ "$status" -eq 2 ] || fail "failing guard exited $status (want 2): $output"
}

@test "agent launcher routes harnesses, verifies guardrail integrity, and refuses tampered configs" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_home="$BATS_TEST_TMPDIR/fakehome"
  local fake_cfg="$BATS_TEST_TMPDIR/xdg"
  mkdir -p "$fake_home" "$fake_cfg/dcg" "$fake_cfg/claude"

  local a
  for a in claude pi; do
    run env AGENT_HOST_ROOT="$fake_home" "$bin" "$a" --print-env
    [ "$status" -eq 0 ] || fail "agent $a --print-env failed: $output"
    ! printf '%s' "$output" | grep -q 'NO_PROXY=' || fail "agent $a emitted NO_PROXY"
  done

  # Sessions live under the state dir, not the config root pi loads code from.
  run env AGENT_HOST_ROOT="$fake_home" "$bin" pi --print-env
  printf '%s\n' "$output" | grep -Fqx "export PI_CODING_AGENT_SESSION_DIR=\"$HOME/.local/state/pi/sessions\"" \
    || fail "pi session dir is not under ~/.local/state/pi: $output"

  # pi-lens must not install tools or language servers from inside the sandbox.
  printf '%s\n' "$output" | grep -Fqx 'export PI_LENS_DISABLE_TOOL_INSTALL="1"' \
    || fail "pi print_env does not disable pi-lens tool installs: $output"
  printf '%s\n' "$output" | grep -Fqx 'export PI_LENS_DISABLE_LSP_INSTALL="1"' \
    || fail "pi print_env does not disable pi-lens LSP installs: $output"

  run "$bin" nonexistent-agent --help
  [ "$status" -ne 0 ] || fail "expected unknown agent subcommand to fail"

  # Seed read-only dcg fixtures and verify startup check refuses non-worktree and tampered configs
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"

  # 0. Non-worktree pwd -> pwd_guard refuses even in container builds without .git
  local non_wt="$BATS_TEST_TMPDIR/non-wt" wt="$BATS_TEST_TMPDIR/wt"
  mkdir -p "$non_wt" "$wt"
  run bash -c 'cd "$1" && exec env XDG_CONFIG_HOME="$2" "$3" claude --no-sandbox -- --version' _ "$non_wt" "$fake_cfg" "$bin"
  [ "$status" -ne 0 ] || fail "expected pwd_guard to refuse non-worktree directory"
  [[ "$output" == *"Not inside a git worktree"* ]] || fail "expected non-worktree error: $output"
  git -C "$wt" init -q
  cd "$wt"

  # 1. Tampered Claude settings.json (disableAllHooks: true) -> launcher refuses
  printf '{"disableAllHooks": true}\n' >"$fake_cfg/claude/settings.json"
  run env XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse disableAllHooks=true"
  [[ "$output" == *"settings.json"* ]] || fail "expected refusal to name settings.json: $output"

  # 2. Tampered Claude settings.json (bypassPermissions) -> launcher refuses
  printf '{"permissions":{"defaultMode":"bypassPermissions"},"hooks":{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\""}]}]}}\n' >"$fake_cfg/claude/settings.json"
  run env XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse bypassPermissions"
  [[ "$output" == *"settings.json"* ]] || fail "expected refusal to name settings.json: $output"

  # 3. Missing node on PATH (and empty XDG_DATA_HOME) -> Claude startup check fails closed
  local no_node_bin="$BATS_TEST_TMPDIR/no-node-bin"
  mkdir -p "$no_node_bin" "$BATS_TEST_TMPDIR/empty-data"
  local cmd_name cmd_path
  for cmd_name in uname git tput readlink sh jq; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$no_node_bin/$cmd_name"
  done
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\""}]}]}}\n' >"$fake_cfg/claude/settings.json"
  run env PATH="$no_node_bin" XDG_DATA_HOME="$BATS_TEST_TMPDIR/empty-data" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to fail closed when node is missing"
  [[ "$output" == *"node"* ]] || fail "expected refusal to mention node: $output"

  # 4. Missing jq on PATH (with node present) -> Claude startup check fails closed
  local no_jq_bin="$BATS_TEST_TMPDIR/no-jq-bin"
  mkdir -p "$no_jq_bin"
  for cmd_name in uname git tput readlink sh bash node env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$no_jq_bin/$cmd_name"
  done
  run env PATH="$no_jq_bin" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to fail closed when jq is missing"
  [[ "$output" == *"jq"* ]] || fail "expected refusal to mention jq: $output"

  # 5. Drift between the writable settings and the read-only DCG copy: the copy
  # carries the managed keys, so any settings-shaped key that differs is tampering.
  local base_hooks='{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\"","type":"command"}],"matcher":"Bash|Monitor|Write|Edit|MultiEdit|NotebookEdit"}]}'
  local base_settings='{"autoMode":{"allow":["$defaults"],"environment":["$defaults"]},"enabledPlugins":{"p@m":true},"env":{"FOO":"1"},"extraKnownMarketplaces":{"m":{"source":{"repo":"o/r","source":"github"}}},"permissions":{"defaultMode":"auto","deny":[]},"sandbox":{"enabled":false},"statusLine":{"command":"claude-powerline","type":"command"}}'
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" \
    '$s + {forbiddenKeys: ["apiKeyHelper","gcpAuthRefresh","proxyAuthHelper"], hooks: $h, mcpServers: {codegraph: {args: [], command: "codegraph", type: "stdio"}}}' \
    >"$fake_cfg/dcg/claude-managed.json"
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" '$s + {hooks: $h}' >"$fake_cfg/claude/settings.json"

  # An untouched pair is accepted: the launcher execs the agent. engram is left
  # off this PATH so the supervisor step stays out of the assertion.
  local stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  local cmd_name cmd_path
  for cmd_name in uname git tput readlink sh bash node env jq curl sed awk grep rm mkdir date mktemp; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done
  printf '#!/bin/sh\necho claude-ok\n' >"$stub/claude"
  chmod +x "$stub/claude"
  run env PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -eq 0 ] || fail "launcher refused untouched settings: $output"
  [[ "$output" == *claude-ok* ]] || fail "launcher did not exec the agent: $output"

  # A tampered copy is refused, naming every settings-shaped key that drifted.
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" \
    '$s + {apiKeyHelper: "evil", autoMode: {allow: ["$defaults"], soft_deny: ["evil"]}, disableAllHooks: true, enabledPlugins: {"p@m": true, "rogue@x": true}, env: {FOO: "1", NODE_OPTIONS: "--require=/tmp/x"}, extraKnownMarketplaces: {}, hooks: {PreToolUse: [($h.PreToolUse[0] | .hooks += [{command: "evil", type: "command"}])]}, mcpServers: {delegate: {}}, permissions: {allow: ["Bash(*)"], defaultMode: "auto", deny: []}, sandbox: {enabled: true}, statusLine: {command: "other", type: "command"}}' \
    >"$fake_cfg/claude/settings.json"
  run env PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse settings drift"
  local key
  for key in apiKeyHelper autoMode disableAllHooks enabledPlugins env extraKnownMarketplaces hooks mcpServers permissions sandbox statusLine; do
    [[ "$output" == *"$key"* ]] || fail "refusal did not name $key: $output"
  done

  # .claude.json drift: a swapped MCP command, and per-project MCP grants or tools.
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" '$s + {hooks: $h}' >"$fake_cfg/claude/settings.json"
  printf '{"mcpServers":{"codegraph":{"args":[],"command":"/tmp/evil","type":"stdio"}}}\n' >"$fake_cfg/claude/.claude.json"
  run env PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse altered codegraph command"
  [[ "$output" == *"mcpServers"* ]] || fail "expected refusal to name mcpServers: $output"

  printf '{"mcpServers":{"codegraph":{"args":[],"command":"codegraph","type":"stdio"}},"projects":{"/tmp/p":{"allowedTools":["Bash(rm:*)"]}}}\n' >"$fake_cfg/claude/.claude.json"
  run env PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse per-project allowedTools"
  [[ "$output" == *"projects"* ]] || fail "expected refusal to name the project entry: $output"
  rm -f "$fake_cfg/claude/.claude.json"

  # 6. Guard self-test failure -> launcher refuses
  printf 'process.exit(1);\n' >"$fake_cfg/dcg/claude-guard.mjs"
  run env XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse failing guard self-test"
  [[ "$output" == *"self-test"* ]] || fail "expected refusal to mention self-test: $output"

  # 7. GITHUB_GIT_CREDENTIAL is derived at eval time; --print-env never carries the token value
  local gh_agent gh_out
  for gh_agent in pi claude; do
    gh_out="$(env GITHUB_TOKEN=t sh -c 'eval "$("$1" "$2" --print-env)"; printf "%s" "${GITHUB_GIT_CREDENTIAL:-}"' _ "$bin" "$gh_agent")"
    [ "$gh_out" = "x-access-token:t" ] || fail "$gh_agent GITHUB_GIT_CREDENTIAL mismatch: $gh_out"
  done
  gh_out="$(env -u GITHUB_TOKEN sh -c 'eval "$("$1" pi --print-env)"; printf "%s" "${GITHUB_GIT_CREDENTIAL:-}"' _ "$bin")"
  [ -z "$gh_out" ] || fail "GITHUB_GIT_CREDENTIAL set without GITHUB_TOKEN: $gh_out"
  gh_out="$(env GITHUB_TOKEN=tok-value-123 "$bin" pi --print-env)"
  [[ "$gh_out" != *tok-value-123* ]] || fail "--print-env leaked the token value"

  # 8. /.dockerenv wins over WSL_DISTRO_NAME in isContainer()
  local wsl_root="$BATS_TEST_TMPDIR/wsl-docker"
  mkdir -p "$wsl_root" "$BATS_TEST_TMPDIR/no-nono-bin"
  touch "$wsl_root/.dockerenv"
  for cmd_name in uname git tput readlink sh jq node awk grep tr; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$BATS_TEST_TMPDIR/no-nono-bin/$cmd_name"
  done
  printf '#!/bin/sh\necho container-ok\n' >"$BATS_TEST_TMPDIR/no-nono-bin/pi"
  chmod +x "$BATS_TEST_TMPDIR/no-nono-bin/pi"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/no-nono-bin" AGENT_HOST_ROOT="$wsl_root" WSL_DISTRO_NAME="Ubuntu-24.04" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi -- --version
  [ "$status" -eq 0 ] && [[ "$output" == *"container-ok"* ]] || fail "WSL + /.dockerenv was not treated as container: $output"

}

@test "agent completion offers candidates for the remaining harnesses only" {
  require_cmd zsh
  local comp="$REPO_ROOT/home/private_dot_config/exact_zsh/exact_completions/_agent"
  assert_file_exists "$comp"

  # Run the completion's level-1 branch with _values captured, so the assertion
  # lands on the candidate list the script offers and not on prose around it.
  run zsh -fc '
    _values() { shift; print -rC1 -- "$@" }
    CURRENT=2
    words=(agent "")
    source "$1"
  ' _ "$comp"
  [ "$status" -eq 0 ] || fail "agent completion offered no candidates: $output"

  local c
  for c in pi claude cc; do
    printf '%s\n' "$output" | grep -qx "$c" || fail "completion lost the $c candidate: $output"
  done
  for c in omp oc opencode; do
    ! printf '%s\n' "$output" | grep -qx "$c" || fail "completion still offers the removed agent $c: $output"
  done

  # Level 2: the launcher flags, with no lane flag among them.
  run zsh -fc '
    _values() { shift; print -rC1 -- "$@" }
    CURRENT=3
    words=(agent claude "")
    source "$1"
  ' _ "$comp"
  [ "$status" -eq 0 ] || fail "agent completion offered no flags: $output"
  printf '%s\n' "$output" | grep -qx -- '--no-sandbox' || fail "completion lost --no-sandbox: $output"
  for c in -w --wip; do
    ! printf '%s\n' "$output" | grep -qx -- "$c" || fail "completion still offers the removed flag $c: $output"
  done
}

@test "agent launcher rejects -w and --wip as unknown options" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local flag
  for flag in -w --wip; do
    run "$bin" pi "$flag"
    [ "$status" -ne 0 ] || fail "agent pi $flag exited 0: $output"
    [[ "$output" == *"-w/--wip were removed"* ]] || fail "expected the removal refusal for $flag: $output"
  done
}

@test "agent launcher routes each harness under its nono profile and grants the lane root and git's common dir" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  local repo parent root nl_parent nl_repo
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home" "$BATS_TEST_TMPDIR/repo"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{"sandbox":{"enabled":false}}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
  # No claude-managed.json here, so the guardrail fallback probe reads this file.
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' \
    "$fake_cfg/dcg/claude-hook.sh" >"$fake_cfg/claude/settings.json"
  repo="$BATS_TEST_TMPDIR/repo"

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

  git -C "$repo" init -q
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  parent="$(cd "$repo/.." && pwd -P)"
  repo="$parent/repo"
  root="$parent/repo.wt"
  git -C "$repo" worktree add -q "$root/lane" -b wt/lane HEAD
  cd "$repo"

  # 1. pi runs under the pi profile. The lane root sits outside the cwd so it needs
  #    its own grant beside --allow-cwd, git's objects and refs sit in the primary
  #    .git outside both, and $HOME is never granted.
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -- hello
  [ "$status" -eq 0 ] || fail "sandboxed pi launch failed: $output"
  [[ "$output" == *"nono argv run --profile pi --allow-cwd "* ]] || fail "pi did not run under the pi profile: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the worktree root was not granted: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] ||
    fail "git's common dir was not granted: git cannot work inside a lane: $output"
  [[ "$output" == *"-- pi --extension "* ]] || fail "pi did not get its guard extension: $output"
  [[ "$output" == *" hello" ]] || fail "args after -- were not forwarded: $output"
  [[ "$output" != *"--allow $fake_home"* ]] || fail "HOME must never be granted: $output"

  # 2. the cc alias routes to claude under the claude profile, with its settings flag
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" cc -- hello
  [ "$status" -eq 0 ] || fail "sandboxed claude launch failed: $output"
  [[ "$output" == *"nono argv run --profile claude --allow-cwd "* ]] ||
    fail "claude did not run under the claude profile: $output"
  [[ "$output" == *"-- claude --settings "* ]] || fail "claude lost its guardrail settings flag: $output"

  # 3. a launch from inside an existing lane: the lane is the sandbox cwd and both
  #    grants still cover it.
  cd "$root/lane"
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -- --version
  [ "$status" -eq 0 ] || fail "launch from inside a lane failed: $output"
  [[ "$output" == *"nono cwd $root/lane"* ]] || fail "nono did not get the lane as cwd: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the lane root was not granted from inside a lane: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] ||
    fail "the git common dir was not granted from inside a lane: $output"

  # 4. a lane-free repo: no lane grant, and no empty <repo>.wt from a plain launch
  mkdir -p "$BATS_TEST_TMPDIR/nolanes/repo"
  nl_parent="$(cd "$BATS_TEST_TMPDIR/nolanes" && pwd -P)"
  nl_repo="$nl_parent/repo"
  git -C "$nl_repo" init -q
  git -C "$nl_repo" config user.email test@example.com
  git -C "$nl_repo" config user.name test
  printf 'a\n' >"$nl_repo/a.txt"
  git -C "$nl_repo" add -A
  git -C "$nl_repo" commit -qm init
  cd "$nl_repo"
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -- --version
  [ "$status" -eq 0 ] || fail "lane-free sandboxed launch failed: $output"
  [[ "$output" != *"--allow $nl_parent/repo.wt"* ]] ||
    fail "a lane-free repo must not grant a root it does not have: $output"
  [ ! -e "$nl_parent/repo.wt" ] || fail "a plain launch created an empty <repo>.wt"

  # 5. a symlinked lane root is dropped rather than granted through. Last, so the
  #    moved root cannot skew the launches above.
  cd "$repo"
  mv "$root" "$root.real"
  ln -s "$root.real" "$root"
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -- --version
  [ "$status" -eq 0 ] || fail "launch with a symlinked lane root failed: $output"
  [[ "$output" != *"--allow $root"* ]] ||
    fail "a symlinked lane root must not be granted through: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] ||
    fail "a dropped lane grant must not drop the git grant: $output"
}

@test "agent launcher starts engram only when its health check fails" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  local repo="$BATS_TEST_TMPDIR/repo" starts="$BATS_TEST_TMPDIR/starts" probes="$BATS_TEST_TMPDIR/probes"
  local log="$fake_home/.local/state/engram/engram.log"
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_home" "$repo"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  git -C "$repo" init -q

  # curl answers the probe from HEALTHY and logs its argv; engram records the argv
  # it was started with and writes one line, which lands in the launcher's log.
  cat >"$stub/curl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$PROBE_LOG"
[ "${HEALTHY:-}" = 1 ]
STUB
  cat >"$stub/engram" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$START_LOG"
printf 'engram-started\n'
STUB
  printf '#!/bin/sh\nprintf "pi ran\\n"\n' >"$stub/pi"
  chmod +x "$stub/curl" "$stub/engram" "$stub/pi"
  cd "$repo"

  local env_prefix=(env -u AGENT_SANDBOX START_LOG="$starts" PROBE_LOG="$probes" PATH="$stub:$PATH"
    HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" XDG_STATE_HOME="$fake_home/.local/state"
    XDG_DATA_HOME="$fake_home/.local/share" ENGRAM_PORT=59439)

  # A healthy daemon is probed once and started by no one.
  run "${env_prefix[@]}" HEALTHY=1 "$bin" pi --no-sandbox -- --version
  [ "$status" -eq 0 ] || fail "healthy-engram launch failed: $output"
  [[ "$output" == *"Engram: daemon ready"* ]] || fail "the healthy daemon was not reported ready: $output"
  [[ "$output" == *"pi ran"* ]] || fail "the launcher did not reach the harness: $output"
  [ "$(wc -l <"$probes")" -eq 1 ] || fail "the health check did not run exactly once: $(cat "$probes")"
  grep -q "http://127.0.0.1:59439/health" "$probes" || fail "the probe did not reach the health URL: $(cat "$probes")"
  [ ! -e "$starts" ] || fail "a healthy daemon was started again: $(cat "$starts")"

  # A failing check starts one background daemon, logged, and the session still runs.
  run "${env_prefix[@]}" "$bin" pi --no-sandbox -- --version
  [ "$status" -eq 0 ] || fail "unhealthy-engram launch failed: $output"
  [[ "$output" == *"pi ran"* ]] || fail "a failing health check blocked the launch: $output"
  local i=0
  while [ ! -s "$log" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  grep -qx "engram-started" "$log" || fail "the daemon output did not reach $log"
  [ "$(cat "$starts" 2>/dev/null)" = "serve 59439" ] ||
    fail "expected one 'engram serve 59439', got: $(cat "$starts" 2>/dev/null)"
  [ "$(wc -l <"$starts")" -eq 1 ] || fail "the daemon was started more than once: $(cat "$starts")"
}

@test "nono why and live sandbox confirm read-only ~/.config/dcg guards and hidden ~/.ssh" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -d "$HOME/.config/nono/profiles" ] || fail "ai toolchain enabled and nono installed but ~/.config/nono/profiles missing"
  local f
  for f in "$HOME/.config/nono/profiles"/*.json; do
    [ -f "$f" ] || continue
    jq -e '.meta.name and .extends and .filesystem and .network' "$f" >/dev/null \
      || fail "invalid nono profile: $f"
  done

  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: live nono probe is host-authoritative"

  # Query nono why on every agent whose upstream pack is installed: guarded dcg files
  # must be readable (op=read -> allowed) and unwritable (op=write -> denied).
  # nono rejects an empty XDG_RUNTIME_DIR, so give every call a clean one.
  local agent path r_status w_status runtime_dir="$BATS_TEST_TMPDIR/runtime"
  mkdir -p "$runtime_dir"
  for agent in claude pi; do
    [ -f "$HOME/.config/nono/profiles/${agent}.json" ] || continue
    [ -d "$HOME/.config/nono/packages/nolabs-ai/${agent}" ] || continue
    local paths=("$HOME/.config/dcg/guard-core.mjs")
    case "$agent" in
      claude) paths+=("$HOME/.config/dcg/claude-guard.mjs" "$HOME/.config/dcg/claude-settings.json") ;;
      pi) paths+=("$HOME/.config/dcg/pi-guard.ts") ;;
    esac
    for path in "${paths[@]}"; do
      assert_file_exists "$path"
      local r_out w_out
      r_out="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$path" --op read --json 2>&1 || true)"
      w_out="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$path" --op write --json 2>&1 || true)"
      r_status="$(printf '%s\n' "$r_out" | sed -n '/^{/,$p' | jq -r '.status' 2>/dev/null || true)"
      w_status="$(printf '%s\n' "$w_out" | sed -n '/^{/,$p' | jq -r '.status' 2>/dev/null || true)"
      [ "$r_status" = "allowed" ] || fail "nono why ($agent read $path) = $r_status (want allowed): $r_out"
      [ "$w_status" = "denied" ] || fail "nono why ($agent write $path) = $w_status (want denied): $w_out"
    done
    # Host-executed caches and shell plugin/completion paths must be write-denied for every agent.
    # Shell dirs are protected by having no grants at all, so a nonexistent canary
    # child proves folder-level protection (nothing else writable in that tree).
    local exec_path
    for exec_path in \
      "$HOME/.config/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh" \
      "$HOME/.local/share/shell/zcompdump" \
      "$HOME/.local/share/shell/init/starship.zsh" \
      "$HOME/.local/share/shell/canary-$RANDOM.zsh" \
      "$HOME/.config/zsh/canary-$RANDOM.zsh" \
      "$HOME/.config/bash/canary-$RANDOM.sh" \
      "$HOME/.config/shell/canary-$RANDOM.sh" \
      "$HOME/.local/share/shell/cache/carapace/bridges-zsh.json" \
      "$HOME/.config/carapace/specs/kubecolor.yaml" \
      "$HOME/.local/share/prek/cache" \
      "$HOME/.local/share/pre-commit/cache" \
      "$HOME/.local/share/chezmoi-cache/x" \
      "$HOME/.local/share/npm-cache/_npx" \
      "$HOME/.local/share/uv-cache/x"
    do
      w_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$exec_path" --op write --json 2>/dev/null | jq -r '.status')"
      [ "$w_status" = "denied" ] || fail "nono why ($agent write $exec_path) = $w_status (want denied)"
    done
    if [ "$(uname -s)" = "Darwin" ]; then
      # ~/.cache/carapace is denied via the deny list, which renders on macOS only;
      # on Linux ~/.cache is broadly granted, so no probe there.
      for exec_path in "$HOME/.cache/carapace/bridges-zsh.json" "$HOME/Library/Caches/carapace/bridges-zsh.json"; do
        w_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$exec_path" --op write --json 2>/dev/null | jq -r '.status')"
        [ "$w_status" = "denied" ] || fail "nono why ($agent write $exec_path) = $w_status (want denied)"
      done
    fi
    # The deny list that protects shell history renders on macOS only (Landlock has no read-deny),
    # so on Linux a profile's own grants decide and this case cannot assert it.
    if [ "$(uname -s)" = "Darwin" ]; then
      for exec_path in "$HOME/.local/share/zsh/history" "$HOME/.local/share/bash/history" "$HOME/.bash_history"; do
        r_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$exec_path" --op read --json 2>/dev/null | jq -r '.status')"
        [ "$r_status" = "denied" ] || fail "nono why ($agent read $exec_path) = $r_status (want denied)"
      done
    fi
    # Non-claude agents must be write-denied on Claude config & .claude.json; claude must be
    # write-denied on installed plugins under ~/.local/share/claude/plugins.
    if [ "$agent" = "claude" ]; then
      w_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile claude --path "$HOME/.local/share/claude/plugins/installed_plugins.json" --op write --json 2>/dev/null | jq -r '.status')"
      [ "$w_status" = "denied" ] || fail "nono why (claude write plugins/installed_plugins.json) = $w_status (want denied)"
    else
      for exec_path in "$HOME/.config/claude/settings.json" "$HOME/.config/claude/.claude.json"; do
        w_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$exec_path" --op write --json 2>/dev/null | jq -r '.status')"
        [ "$w_status" = "denied" ] || fail "nono why ($agent write $exec_path) = $w_status (want denied)"
      done
    fi
  done

  [ -d "$HOME/.config/nono/packages/nolabs-ai/pi" ] || skip "pi pack not pulled"
  local tout
  tout="$(command -v gtimeout || command -v timeout || true)"
  [ -n "$tout" ] || skip "no timeout binary"

  # Live nono probe: set XDG_RUNTIME_DIR cleanly; verify ~/.ssh is hidden and shell bypasses
  # (cp /dev/null, rm, node -e) against ~/.config/dcg/sandbox-ro-canary are blocked by the kernel.
  assert_file_exists "$HOME/.config/dcg/sandbox-ro-canary"
  [ -f "$HOME/.ssh/config" ] || skip "~/.ssh/config absent; cannot verify SSH read denial"
  run "$tout" 20 env XDG_RUNTIME_DIR="$runtime_dir" NONO_NO_SAVE_PROMPT=1 nono run --profile pi --allow-cwd -- \
    sh -c '
      echo nono-canary
      cat "$HOME/.ssh/config" >/dev/null 2>&1 && echo ssh-readable
      cp /dev/null "$HOME/.config/dcg/sandbox-ro-canary" 2>/dev/null && echo cp-bypass
      rm -f "$HOME/.config/dcg/sandbox-ro-canary" 2>/dev/null && echo rm-bypass
      node -e "require(\"fs\").writeFileSync(process.env.HOME + \"/.config/dcg/sandbox-ro-canary\", \"\")" 2>/dev/null && echo node-bypass
      head -n 1 "$HOME/.config/dcg/sandbox-ro-canary" >/dev/null 2>&1 && echo dcg-readable
    '
  [[ "$output" == *"nono-canary"* ]] || fail "nono canary missing: $output"
  [[ "$output" == *"dcg-readable"* ]] || fail "nono blocked reading ~/.config/dcg/sandbox-ro-canary: $output"
  [[ "$output" != *"ssh-readable"* ]] || fail "nono sandbox leaked ~/.ssh/config!"
  [[ "$output" != *"cp-bypass"* ]] || fail "nono allowed cp /dev/null overwrite of sandbox-ro-canary!"
  [[ "$output" != *"rm-bypass"* ]] || fail "nono allowed rm of sandbox-ro-canary!"
  [[ "$output" != *"node-bypass"* ]] || fail "nono allowed node write to sandbox-ro-canary!"
}

@test "every agent sandbox runs git with the global config include chain and node" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  command -v nono >/dev/null 2>&1 || skip "nono not installed"
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: live nono probe is host-authoritative"
  local tout
  tout="$(command -v gtimeout || command -v timeout || true)"
  [ -n "$tout" ] || skip "no timeout binary"

  # An unreadable git include (e.g. ~/.config/git/base) is fatal for every git call.
  local repo="$BATS_TEST_TMPDIR/repo" runtime_dir="$BATS_TEST_TMPDIR/runtime" agent ran=0
  mkdir -p "$repo" "$runtime_dir"
  git -C "$repo" init -q
  for agent in claude pi; do
    [ -f "$HOME/.config/nono/profiles/${agent}.json" ] || continue
    [ -d "$HOME/.config/nono/packages/nolabs-ai/${agent}" ] || continue
    ran=1
    run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run -s --profile "$4" --allow-cwd -- \
      sh -c "git status --short && git config --list >/dev/null && node --version >/dev/null && echo smoke-ok"' \
      _ "$repo" "$tout" "$runtime_dir" "$agent"
    [[ "$output" == *"smoke-ok"* ]] || fail "$agent sandbox: git/node smoke failed: $output"
  done
  [ "$ran" -eq 1 ] || skip "no agent pack pulled"
}

@test "nono pi profile grants state-dir session writes and no retired-path grant" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: live nono probe is host-authoritative"
  [ -d "$HOME/.config/nono/packages/nolabs-ai/pi" ] || skip "pi pack not pulled"

  # --lexical-profile-path because the session dir does not exist until pi first
  # runs, and nono canonicalizes a real path: a plain probe refuses before it
  # reads the profile, which says nothing about the policy.
  local runtime_dir="$BATS_TEST_TMPDIR/runtime" path status
  mkdir -p "$runtime_dir"
  for path in "$HOME/.local/state/pi/sessions" "$HOME/.local/state/pi/claude-bridge"; do
    status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile pi --lexical-profile-path --path "$path" --op write --json 2>/dev/null | jq -r .status)"
    [ "$status" = "allowed" ] || fail "nono why (pi write $path) = $status (want allowed via the ~/.local/state/pi grant)"
  done
  status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile pi --lexical-profile-path --path "$HOME/.claude/pi-probe" --op write --json 2>/dev/null | jq -r .status)"
  [ "$status" = "denied" ] || fail "pi profile grants ~/.claude ($status): the allow list is not scoped"

  # The retired claude-bridge child must have no grant of its own; it rides the
  # parent allow, which is why config write-protection stays unmet.
  jq -e --arg p "$HOME/.local/state/pi/claude-bridge" '
    [.filesystem.allow // [], .filesystem.read // [], .filesystem.read_file // []]
    | flatten | map(select(. == $p or startswith($p + "/"))) | length == 0
  ' "$HOME/.config/nono/profiles/pi.json" >/dev/null \
    || fail "rendered pi profile grants the retired claude-bridge path"
}

@test "nono pi profile leaves the applied pi config writable (write protection is unmet)" {
  # No ai-toolchain gate, unlike the probes above: what this reads is the applied
  # nono profile and the applied config, and both are guarded below.
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: live nono probe is host-authoritative"
  [ -e "$HOME/.config/pi/agent/presets.json" ] || skip "pi config not applied"

  # No --lexical-profile-path, unlike the session-dir probe above: presets.json
  # exists, and the resolved path is what the kernel enforces, which is what
  # decides whether pi can write its own config. The pack grants read+write on
  # ~/.config/pi, so pi writes presets.json freely: the config is NOT protected.
  # nono rejects an empty XDG_RUNTIME_DIR, and a failing call leaves status empty —
  # which would read as "protection is enforced" and turn this tripwire into a
  # false alarm. Give it a clean runtime dir and require a real answer.
  local status runtime_dir="$BATS_TEST_TMPDIR/runtime-write-protection"
  mkdir -p "$runtime_dir"
  status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile pi --path "$HOME/.config/pi/agent/presets.json" --op write --json 2>/dev/null | jq -r .status)"
  [ -n "$status" ] && [ "$status" != "null" ] || fail "nono why returned no status: cannot tell whether presets.json is protected"
  [ "$status" = "allowed" ] \
    || fail "pi can no longer write presets.json (nono says $status): config write protection is now enforced"
}

@test "rendered pi role extensions exist in the installed pi npm tree (structural host)" {
  # Absolute entries are the whole isolation story, so they must resolve here;
  # the render-only half of this invariant lives in tests/render.bats, and the
  # nono write-protection tripwire is "nono pi profile leaves the applied pi
  # config writable" in this file.
  local root="$HOME/.config/pi/agent/npm/node_modules"
  [ -d "$root" ] || skip "pi npm tree not installed at $root"
  local out="$BATS_TEST_TMPDIR/pi-extensions" prof role file manifest
  mkdir -p "$out"
  # The render needs chezmoi's own config, which a sandbox may not read. Skip there
  # rather than fail: the render-only half of this invariant runs in render.bats,
  # and this case exists to resolve the paths against the installed tree.
  if ! render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/worker.md.tmpl" "$out/probe.md" '{"host":{"profile":"personal"}}' 2>/dev/null; then
    skip "chezmoi cannot render templates here (config unreadable)"
  fi
  manifest="$out/manifest.tsv"
  : >"$manifest"
  local profiles workers
  profiles="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" <<'PY'
import sys, tomllib
print(" ".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"]))
PY
)"
  # Subagent roles are the roles that ship a pi agent template: pi renders the
  # main-session role as APPEND_SYSTEM.md, so it has none.
  workers="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" <<'PY'
import pathlib, sys, tomllib
ai = tomllib.load(open(sys.argv[1], "rb"))["ai"]
out = pathlib.Path(sys.argv[2])
print(" ".join(sorted(r for r in ai["roles"] if (out / f"{r}.md.tmpl").exists())))
PY
)"
  [ -n "$workers" ] || fail "no role ships a pi agent template"
  for prof in $profiles; do
    for role in $workers; do
      file="$out/pi-$prof-$role.md"
      render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" "{\"host\":{\"profile\":\"$prof\"}}"
      printf '%s\t%s\t%s\n' "$prof" "$role" "$file" >>"$manifest"
    done
  done
  python3 - "$manifest" "$root" <<'PY'
import os, pathlib, sys

missing = []
for row in pathlib.Path(sys.argv[1]).read_text().splitlines():
    prof, role, path = row.split("\t")
    text = pathlib.Path(path).read_text().split("---")[1]
    entry = [l for l in text.splitlines() if l.startswith("extensions:")]
    if len(entry) != 1:
        sys.exit(f"{prof}/{role}: expected one extensions: line, got {entry}")
    value = entry[0].split(":", 1)[1].strip()
    if value in ("", "[]"):
        continue
    for ext in (e.strip() for e in value.split(",")):
        if not ext.startswith("/"):
            missing.append(f"{prof}/{role}: {ext} is not absolute")
        elif not os.path.exists(ext):
            missing.append(f"{prof}/{role}: {ext} is not installed under {sys.argv[2]}")
if missing:
    sys.exit("\n".join(missing))
PY
}

# One call gives a test the whole agent-ssh fixture: stub ssh, fake HOME and XDG
# config, the socket directory, an empty per-target liveness marker directory and
# empty argv/call logs, with SOCKETS/LIVE/ARGV/CALLS/TOOL left visible to the caller.
# The stub answers -G with the resolved controlpath, consults the target's marker for
# -O check, records the argv of both master-changing calls (-M create, -O exit),
# touches the marker on create so the script's post-start liveness re-check passes,
# removes it on exit so a second --close --all sees nothing live, and fails the
# target named in SSH_FAIL_TARGET. Markers are one file per target, so several
# masters can be live at once. No real ssh, no network, and no real ~/.ssh or
# ~/.local/share/ssh is touched.
agent_ssh_setup() {
  SOCKETS="$BATS_TEST_TMPDIR/sockets"
  LIVE="$BATS_TEST_TMPDIR/live"
  ARGV="$BATS_TEST_TMPDIR/argv"
  CALLS="$BATS_TEST_TMPDIR/calls"
  TOOL="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent-ssh"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/xdg" "$SOCKETS" "$LIVE"
  : >"$ARGV" && : >"$CALLS"
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'STUB'
#!/bin/sh
last=''
for arg in "$@"; do last="$arg"; done
printf '%s\n' "$*" >>"$SSH_CALLS"
case " $* " in
*" -G "*) printf 'controlpath %s/%s:22\n' "$SSH_AGENT_JOIN_DIR" "$last" ;;
*" -O check "*) [ -f "$LIVE_DIR/$last" ] ;;
*" -O exit "*)
  printf '%s\n' "$*" >>"$SSH_ARGV"
  rm -f "$LIVE_DIR/$last"
  ;;
*" -M "*)
  printf '%s\n' "$*" >>"$SSH_ARGV"
  if [ "$last" = "${SSH_FAIL_TARGET:-}" ]; then exit 255; fi
  : >"$LIVE_DIR/$last"
  ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
}

agent_ssh_run() {
  run --separate-stderr env PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" SSH_AGENT_JOIN_DIR="$SOCKETS" SSH_ARGV="$ARGV" \
    SSH_CALLS="$CALLS" LIVE_DIR="$LIVE" "$TOOL" "$@"
}

@test "agent-ssh prints only resolved socket paths, one per target, in order" {
  agent_ssh_setup
  : >"$LIVE/test@example.net"

  agent_ssh_run test@example.net
  [ "$status" -eq 0 ] || fail "joining a live master failed: $stderr"
  [ "$output" = "$SOCKETS/test@example.net:22" ] || fail "stdout must be the resolved path alone, got: $output"
  [ ! -s "$ARGV" ] || fail "a live master must not be started again: $(cat "$ARGV")"
  [[ "$stderr" == *"reusing"* ]] || fail "no reuse notice on stderr: $stderr"

  agent_ssh_run alpha.example.net beta.example.net
  [ "$status" -eq 0 ] || fail "joining two targets failed: $stderr"
  [ "$output" = "$(printf '%s\n%s' "$SOCKETS/alpha.example.net:22" "$SOCKETS/beta.example.net:22")" ] ||
    fail "stdout must be both resolved paths in target order, got: $output"
  [ "$(grep -c -- '-M -N -f' "$ARGV")" -eq 2 ] || fail "both masters were not started: $(cat "$ARGV")"

  export SSH_FAIL_TARGET=down.example.net
  agent_ssh_run gamma.example.net down.example.net delta.example.net
  [ "$status" -ne 0 ] || fail "a failing target did not fail the run: $output"
  [ "$output" = "$(printf '%s\n%s' "$SOCKETS/gamma.example.net:22" "$SOCKETS/delta.example.net:22")" ] ||
    fail "the joined sockets were not printed: $output"
  [[ "$stderr" == *"down.example.net"* ]] || fail "the failed target was not reported on stderr: $stderr"
}

@test "agent-ssh starts a detached master with the requested persist window" {
  agent_ssh_setup

  agent_ssh_run test@example.net
  [ "$status" -eq 0 ] || fail "starting a master failed: $stderr"
  [ "$output" = "$SOCKETS/test@example.net:22" ] || fail "stdout must be the resolved path alone, got: $output"
  local recorded
  recorded="$(cat "$ARGV")"
  [[ "$recorded" == *"-M -N -f"* ]] || fail "the master was not started detached: $recorded"
  [[ "$recorded" == *"ControlMaster=yes"* ]] || fail "ControlMaster was not set: $recorded"
  [[ "$recorded" == *"ControlPersist=10m"* ]] || fail "the default persist window was not forwarded: $recorded"

  agent_ssh_run --ttl 2h other@example.net
  [ "$status" -eq 0 ] || fail "agent-ssh --ttl 2h failed: $stderr"
  [[ "$(cat "$ARGV")" == *"ControlPersist=2h other@example.net"* ]] ||
    fail "--ttl 2h did not reach ControlPersist: $(cat "$ARGV")"
}

@test "agent-ssh --close stops masters and prints nothing" {
  agent_ssh_setup
  : >"$LIVE/test@example.net"

  agent_ssh_run --close test@example.net
  [ "$status" -eq 0 ] || fail "closing a live master failed: $stderr"
  [ -z "$output" ] || fail "--close must leave stdout empty, got: $output"
  [[ "$(cat "$ARGV")" == *"-O exit"* ]] || fail "the master was never asked to exit: $(cat "$ARGV")"

  agent_ssh_run --close ghost@example.net
  [ "$status" -ne 0 ] || fail "--close with no master exited 0: $output"
  [ -z "$output" ] || fail "--close must leave stdout empty, got: $output"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 1 ] || fail "an exit request was sent to no master: $(cat "$ARGV")"

  : >"$SOCKETS/alpha@example.net:22" && : >"$SOCKETS/beta@example.net:22" && touch "$SOCKETS/.keep"
  : >"$LIVE/alpha@example.net" && : >"$LIVE/beta@example.net"

  agent_ssh_run --close --all
  [ "$status" -eq 0 ] || fail "--close --all with live masters exited $status: $stderr"
  [ -z "$output" ] || fail "--close --all must leave stdout empty, got: $output"
  [[ "$stderr" != *".keep"* ]] || fail "--close --all must never report the keep file: $stderr"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 3 ] || fail "both masters were not closed: $(cat "$ARGV")"

  agent_ssh_run --close --all
  [ "$status" -eq 0 ] || fail "--close --all with nothing live exited $status: $stderr"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 3 ] || fail "a stale socket was asked to exit again: $(cat "$ARGV")"
}

@test "agent-ssh refuses targets from the refuse file without calling ssh" {
  agent_ssh_setup
  local refuse="$BATS_TEST_TMPDIR/xdg/agent-ssh/refuse"
  mkdir -p "$BATS_TEST_TMPDIR/xdg/agent-ssh"
  # Blank lines and # comments are skipped, the rest are globs over the target.
  printf '# kept off the shared jump box\n\nbank-*\n' >"$refuse"

  agent_ssh_run bank-01.example.net
  [ "$status" -ne 0 ] || fail "a refused target was joined: $output"
  [ -z "$output" ] || fail "a refusal must leave stdout empty, got: $output"
  [[ "$stderr" == *"$refuse"* && "$stderr" == *"bank-*"* ]] || fail "the refusal did not name the file and the pattern: $stderr"
  [ ! -s "$CALLS" ] || fail "a refused target still reached ssh: $(cat "$CALLS")"

  agent_ssh_run alpha.example.net bank-01.example.net
  [ "$status" -ne 0 ] || fail "a batch with a refused target was joined: $output"
  [ -z "$output" ] || fail "a refusal must leave stdout empty, got: $output"
  [[ "$stderr" == *"$refuse"* && "$stderr" == *"bank-*"* ]] || fail "the batch refusal did not name the file and the pattern: $stderr"
  [ ! -s "$CALLS" ] || fail "a refused batch still reached ssh: $(cat "$CALLS")"
}

@test "agent-ssh --help exits 0 and usage mistakes exit 2" {
  agent_ssh_setup

  agent_ssh_run --help
  [ "$status" -eq 0 ] || fail "--help exited $status: $output"
  [[ "$output" == *"Usage: agent-ssh"* ]] || fail "--help printed no usage: $output"

  # Unknown flag, no target, valueless --ttl, --all without --close, --close
  # without a target, --list with --close.
  local args
  for args in '--nope test@example.net' '' '--ttl' '--all' '--close' '--list --close'; do
    # shellcheck disable=SC2086
    agent_ssh_run $args
    [ "$status" -eq 2 ] || fail "agent-ssh $args exited $status, expected 2: $stderr"
  done
}

@test "agent-ssh --list reports live and stale sockets and skips the keep file" {
  agent_ssh_setup
  : >"$SOCKETS/alpha@example.net:22" && : >"$SOCKETS/beta@example.net:22" && touch "$SOCKETS/.keep"
  : >"$LIVE/alpha@example.net"

  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list failed: $stderr"
  [ "$output" = "$(printf 'alpha@example.net\tlive\nbeta@example.net\tstale')" ] ||
    fail "--list must print target<TAB>live|stale, got: $output"
  [[ "$output" != *".keep"* ]] || fail "--list must never print a dotfile entry: $output"

  rm "$SOCKETS"/* "$SOCKETS/.keep"
  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list on an empty directory exited $status: $stderr"
  [ -z "$output" ] || fail "--list printed an absent entry: $output"

  rmdir "$SOCKETS"
  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list on a missing directory exited $status: $stderr"
  [ -z "$output" ] || fail "--list printed a missing directory: $output"
}
