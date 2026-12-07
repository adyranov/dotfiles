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

@test "all enabled agents ship read-only DCG guards and dcg denies destructive commands" {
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

@test "the DCG write guard blocks every protected path, its bypasses, and allows a benign write" {
  require_cmd node
  local core="$REPO_ROOT/home/private_dot_config/exact_dcg/guard-core.mjs"
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/claude-guard.mjs"
  node --check "$core"
  node --check "$hook"

  # A symlink and a symlink/../ traversal must not read as the target they point at.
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

  # NotebookEdit reaches the same guard through notebook_path.
  run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"NotebookEdit\",\"tool_input\":{\"notebook_path\":\"repo/.git/config\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
  [ "$status" -eq 2 ] || fail "NotebookEdit .git/config exited $status (want 2)"

  # An env bypass flag cannot weaken dcg, and Monitor's command is guarded too.
  if command -v dcg >/dev/null 2>&1; then
    run bash -c 'printf %s "$1" | env DCG_BYPASS=1 node "$2"' _ '{"tool_name":"Bash","tool_input":{"command":"rm -rf ~"}}' "$hook"
    [ "$status" -eq 2 ] || fail "DCG_BYPASS=1 weakened the guard (exit $status, want 2)"
    run bash -c 'printf %s "$1" | node "$2"' _ '{"tool_name":"Monitor","tool_input":{"command":"rm -rf ~"}}' "$hook"
    [ "$status" -eq 2 ] || fail "a Monitor destructive command was not blocked (exit $status, want 2)"
  fi

  run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"src/app.ts\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
  [ "$status" -eq 0 ] || fail "benign write exited $status (want 0)"

  # A path that repeats /modules/a must not backtrack: the guard answers in < 50ms.
  run node --input-type=module -e '
    import { fileWriteBlockReason } from "'"$core"'";
    const t0 = performance.now();
    const res = fileWriteBlockReason("/repo/.git" + "/modules/a".repeat(30) + "/notconfig", "/tmp");
    const ms = performance.now() - t0;
    if (res !== null || ms >= 50) process.exit(1);
  '
  [ "$status" -eq 0 ] || fail "the guard-core ReDoS timing check failed: $output"
}

@test "the DCG guard fails closed on bad input and pi-guard blocks a bare ast_grep_replace" {
  require_cmd node
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/claude-guard.mjs"

  run bash -c 'printf "not-json" | node "$1"' _ "$hook"
  [ "$status" -eq 2 ] || fail "malformed stdin exited $status (want 2)"
  run bash -c 'printf %s "$1" | node "$2"' _ '{"tool_name":"Write","tool_input":{"file_path":"src/app.ts"}}' "$hook"
  [ "$status" -eq 2 ] || fail "a relative write with no cwd exited $status (want 2)"

  # pi-guard allows a dry run and blocks a write without one, and blocks an edit
  # of a protected path, a glob, and a path outside the project.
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
}

@test "the Claude hook script exits 2 when node is absent and when the guard fails, and 0 on a benign payload" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh"
  local payload='{"tool_name":"Write","tool_input":{"file_path":"/tmp/dcg-selftest"},"cwd":"/tmp"}'
  assert_file_exists "$src"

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
  [ "$status" -eq 2 ] || fail "a failing guard exited $status (want 2): $output"
}

@test "agent launcher prints each harness's env, keeps the token out of it, and refuses an unknown subcommand" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_home="$BATS_TEST_TMPDIR/fakehome"
  mkdir -p "$fake_home"

  local a
  for a in pi claude; do
    run env AGENT_HOST_ROOT="$fake_home" "$bin" "$a" --print-env
    [ "$status" -eq 0 ] || fail "agent $a --print-env failed: $output"
    ! printf '%s' "$output" | grep -q 'NO_PROXY=' || fail "agent $a emitted NO_PROXY"
  done

  # Sessions live under the state dir, not the config root pi loads code from, and
  # pi-lens must not install tools or language servers inside the sandbox.
  run env AGENT_HOST_ROOT="$fake_home" "$bin" pi --print-env
  printf '%s\n' "$output" | grep -Fqx "export PI_CODING_AGENT_SESSION_DIR=\"$HOME/.local/state/pi/sessions\"" \
    || fail "pi session dir is not under ~/.local/state/pi: $output"
  for a in PI_LENS_DISABLE_TOOL_INSTALL PI_LENS_DISABLE_LSP_INSTALL; do
    printf '%s\n' "$output" | grep -Fqx "export $a=\"1\"" || fail "pi print_env does not set $a: $output"
  done

  # GITHUB_GIT_CREDENTIAL is derived at eval time; --print-env never carries it.
  local stored
  for a in pi claude; do
    stored="$(env GITHUB_TOKEN=t sh -c 'eval "$("$1" "$2" --print-env)"; printf "%s" "${GITHUB_GIT_CREDENTIAL:-}"' _ "$bin" "$a")"
    [ "$stored" = "x-access-token:t" ] || fail "$a GITHUB_GIT_CREDENTIAL mismatch: $stored"
  done
  stored="$(env -u GITHUB_TOKEN sh -c 'eval "$("$1" pi --print-env)"; printf "%s" "${GITHUB_GIT_CREDENTIAL:-}"' _ "$bin")"
  [ -z "$stored" ] || fail "GITHUB_GIT_CREDENTIAL set without GITHUB_TOKEN: $stored"
  stored="$(env GITHUB_TOKEN=tok-value-123 "$bin" pi --print-env)"
  [[ "$stored" != *tok-value-123* ]] || fail "--print-env leaked the token value"

  run "$bin" nonexistent-agent --help
  [ "$status" -ne 0 ] || fail "expected an unknown agent subcommand to fail"
}

@test "agent launcher refuses a non-worktree cwd, tampered settings, a drifted copy, and a broken guard" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_cfg="$BATS_TEST_TMPDIR/xdg" wt="$BATS_TEST_TMPDIR/wt"
  local non_wt="$BATS_TEST_TMPDIR/non-wt" stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$fake_cfg/dcg" "$fake_cfg/claude" "$non_wt" "$wt" "$stub"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"

  # $1 is the PATH the launcher sees; the rest is its argv. The launcher execs
  # claude, so a stub stands in for it.
  launch() {
    local path="$1"
    shift
    run env PATH="$path" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- "$@"
  }
  local cmd_name cmd_path
  for cmd_name in uname git tput readlink sh bash node env jq curl sed awk grep rm mkdir date mktemp; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done
  printf '#!/bin/sh\necho claude-ok\n' >"$stub/claude"
  chmod +x "$stub/claude"

  # Outside a git worktree the launcher refuses before anything else runs.
  run bash -c 'cd "$1" && exec env XDG_CONFIG_HOME="$2" "$3" claude --no-sandbox -- --version' _ "$non_wt" "$fake_cfg" "$bin"
  [ "$status" -ne 0 ] || fail "expected the pwd guard to refuse a non-worktree directory"
  [[ "$output" == *"Not inside a git worktree"* ]] || fail "expected the non-worktree refusal: $output"
  git -C "$wt" init -q
  cd "$wt"

  # The read-only DCG copy carries the managed keys, so any settings-shaped key
  # that differs is tampering; an untouched pair is accepted and the agent runs.
  local base_hooks='{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\"","type":"command"}],"matcher":"Bash|Monitor|Write|Edit|MultiEdit|NotebookEdit"}]}'
  local base_settings='{"autoMode":{"allow":["$defaults"],"environment":["$defaults"]},"enabledPlugins":{"p@m":true},"env":{"FOO":"1"},"extraKnownMarketplaces":{"m":{"source":{"repo":"o/r","source":"github"}}},"permissions":{"defaultMode":"auto","deny":[]},"sandbox":{"enabled":false},"statusLine":{"command":"claude-powerline","type":"command"}}'
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" \
    '$s + {forbiddenKeys: ["apiKeyHelper","gcpAuthRefresh","proxyAuthHelper"], hooks: $h, mcpServers: {codegraph: {args: [], command: "codegraph", type: "stdio"}}}' \
    >"$fake_cfg/dcg/claude-managed.json"
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" '$s + {hooks: $h}' >"$fake_cfg/claude/settings.json"

  # engram is left off this PATH so the supervisor step stays out of the assertion.
  launch "$stub" --version
  [ "$status" -eq 0 ] || fail "the launcher refused untouched settings: $output"
  [[ "$output" == *claude-ok* ]] || fail "the launcher did not exec the agent: $output"

  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" \
    '$s + {apiKeyHelper: "evil", autoMode: {allow: ["$defaults"], soft_deny: ["evil"]}, disableAllHooks: true, enabledPlugins: {"p@m": true, "rogue@x": true}, env: {FOO: "1", NODE_OPTIONS: "--require=/tmp/x"}, extraKnownMarketplaces: {}, hooks: {PreToolUse: [($h.PreToolUse[0] | .hooks += [{command: "evil", type: "command"}])]}, mcpServers: {delegate: {}}, permissions: {allow: ["Bash(*)"], defaultMode: "auto", deny: []}, sandbox: {enabled: true}, statusLine: {command: "other", type: "command"}}' \
    >"$fake_cfg/claude/settings.json"
  launch "$stub" --version
  [ "$status" -ne 0 ] || fail "expected the launcher to refuse settings drift"
  local key
  for key in apiKeyHelper autoMode disableAllHooks enabledPlugins env extraKnownMarketplaces hooks mcpServers permissions sandbox statusLine; do
    [[ "$output" == *"$key"* ]] || fail "the refusal did not name $key: $output"
  done

  # .claude.json drift: a swapped MCP command, and per-project grants.
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" '$s + {hooks: $h}' >"$fake_cfg/claude/settings.json"
  printf '{"mcpServers":{"codegraph":{"args":[],"command":"/tmp/evil","type":"stdio"}}}\n' >"$fake_cfg/claude/.claude.json"
  launch "$stub" --version
  [ "$status" -ne 0 ] || fail "expected the launcher to refuse an altered codegraph command"
  [[ "$output" == *"mcpServers"* ]] || fail "expected the refusal to name mcpServers: $output"
  printf '{"mcpServers":{"codegraph":{"args":[],"command":"codegraph","type":"stdio"}},"projects":{"/tmp/p":{"allowedTools":["Bash(rm:*)"]}}}\n' >"$fake_cfg/claude/.claude.json"
  launch "$stub" --version
  [ "$status" -ne 0 ] || fail "expected the launcher to refuse a per-project allowedTools"
  [[ "$output" == *"projects"* ]] || fail "expected the refusal to name the project entry: $output"
  rm -f "$fake_cfg/claude/.claude.json"

  # A guard whose self-test fails is refused.
  printf 'process.exit(1);\n' >"$fake_cfg/dcg/claude-guard.mjs"
  launch "$stub" --version
  [ "$status" -ne 0 ] || fail "expected the launcher to refuse a failing guard self-test"
  [[ "$output" == *"self-test"* ]] || fail "expected the refusal to mention self-test: $output"
}

# The fallback probe runs instead of the drift comparison whenever the read-only
# claude-managed.json is absent, so these refusals come from the fallback's own jq
# test. The fixture omits the manifest for exactly that reason.
@test "the guardrail fallback refuses hooks off, bypassPermissions, and a foreign PreToolUse hook" {
  launcher_fixture
  local cfg="$BATS_TEST_TMPDIR/xdg/claude/settings.json" hook="$BATS_TEST_TMPDIR/xdg/dcg/claude-hook.sh"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"
  [ ! -e "$BATS_TEST_TMPDIR/xdg/dcg/claude-managed.json" ] || fail "the fixture must omit the manifest to reach the fallback"

  # Untouched settings with no manifest: the fallback accepts and the agent runs.
  launch_unsandboxed claude --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the fallback refused untouched settings: $output"
  [[ "$output" == *"claude argv"* ]] || fail "the fallback did not reach the agent: $output"

  # Every refusal below is the fallback's own verdict on the file it was handed.
  local refused="Guardrail check failed on $cfg"

  # disableAllHooks switches every guardrail hook off from inside the settings file.
  printf '{"disableAllHooks":true,"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' "$hook" >"$cfg"
  launch_unsandboxed claude --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the fallback accepted disableAllHooks: $output"
  [[ "$output" == *"$refused"* && "$output" == *"disableAllHooks"* ]] \
    || fail "expected the fallback refusal to name disableAllHooks: $output"

  # bypassPermissions approves every tool call without asking.
  printf '{"permissions":{"defaultMode":"bypassPermissions"},"hooks":{"PreToolUse":[{"hooks":[{"command":"%s"}]}]}}\n' "$hook" >"$cfg"
  launch_unsandboxed claude --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the fallback accepted bypassPermissions: $output"
  [[ "$output" == *"$refused"* && "$output" == *"bypassPermissions"* ]] \
    || fail "the refusal did not name bypassPermissions: $output"

  # A PreToolUse hook that is not claude-hook.sh runs no guard at all.
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"/usr/local/bin/other-hook.sh"}]}]}}\n' >"$cfg"
  launch_unsandboxed claude --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the fallback accepted a settings file with no claude-hook.sh hook: $output"
  [[ "$output" == *"$refused"* && "$output" == *"claude-hook.sh"* ]] \
    || fail "the refusal did not name the missing claude-hook.sh hook: $output"
}

@test "agent launcher fails closed without node, jq or nono, and treats WSL plus dockerenv as a container" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/fakehome"
  mkdir -p "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home" "$BATS_TEST_TMPDIR/empty-data"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\""}]}]}}\n' >"$fake_cfg/claude/settings.json"

  # A PATH holding only the named commands, so the startup check meets its gap.
  local cmd cmd_path
  thin_path() {
    local dir="$1"
    shift
    mkdir -p "$dir"
    for cmd in "$@"; do
      cmd_path="$(command -v "$cmd" || true)"
      [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$dir/$cmd"
    done
  }
  thin_path "$BATS_TEST_TMPDIR/no-node-bin" uname git tput readlink sh jq
  run env PATH="$BATS_TEST_TMPDIR/no-node-bin" XDG_DATA_HOME="$BATS_TEST_TMPDIR/empty-data" \
    XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected the launcher to fail closed when node is missing"
  [[ "$output" == *"node"* ]] || fail "expected the refusal to mention node: $output"

  thin_path "$BATS_TEST_TMPDIR/no-jq-bin" uname git tput readlink sh bash node env
  run env PATH="$BATS_TEST_TMPDIR/no-jq-bin" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected the launcher to fail closed when jq is missing"
  [[ "$output" == *"jq"* ]] || fail "expected the refusal to mention jq: $output"

  # Off a container the container is not a boundary, so a missing nono must refuse.
  thin_path "$BATS_TEST_TMPDIR/no-nono-bin" uname git tput readlink sh jq node awk grep tr
  printf '#!/bin/sh\necho container-ok\n' >"$BATS_TEST_TMPDIR/no-nono-bin/pi"
  chmod +x "$BATS_TEST_TMPDIR/no-nono-bin/pi"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  local not_container="$BATS_TEST_TMPDIR/not-a-container"
  mkdir -p "$not_container"
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/no-nono-bin" AGENT_HOST_ROOT="$not_container" \
    XDG_CONFIG_HOME="$fake_cfg" "$bin" pi -- --version
  [ "$status" -ne 0 ] || fail "the launcher started without nono on a non-container host: $output"
  [[ "$output" == *"nono not found on PATH"* ]] || fail "expected the refusal to name nono: $output"

  # /.dockerenv wins over WSL_DISTRO_NAME, so no sandbox is applied inside a container.
  local wsl_root="$BATS_TEST_TMPDIR/wsl-docker"
  mkdir -p "$wsl_root"
  touch "$wsl_root/.dockerenv"
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/no-nono-bin" AGENT_HOST_ROOT="$wsl_root" \
    WSL_DISTRO_NAME="Ubuntu-24.04" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi -- --version
  [ "$status" -eq 0 ] && [[ "$output" == *"container-ok"* ]] || fail "WSL + /.dockerenv was not treated as a container: $output"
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

@test "agent launcher trusts an inherited sandbox only through the read-only canary" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" repo="$BATS_TEST_TMPDIR/repo"
  local canary="$fake_cfg/dcg/sandbox-ro-canary"
  mkdir -p "$stub" "$fake_cfg/dcg" "$repo"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  printf '#!/bin/sh\nprintf "nono argv %%s\\n" "$*"\n' >"$stub/nono"
  printf '#!/bin/sh\nprintf "pi ran\\n"\n' >"$stub/pi"
  printf '#!/bin/sh\nexit 0\n' >"$stub/engram"
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  chmod +x "$stub/nono" "$stub/pi" "$stub/engram" "$stub/curl"
  git -C "$repo" init -q
  cd "$repo"
  launch() {
    run env AGENT_SANDBOX=1 PATH="$stub:$PATH" XDG_CONFIG_HOME="$fake_cfg" \
      XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" XDG_DATA_HOME="$BATS_TEST_TMPDIR/data" ENGRAM_PORT=59441 \
      "$bin" pi -- --version
  }

  # A writable canary means no sandbox applied: the marker alone must not skip nono.
  : >"$canary"
  launch
  [ "$status" -eq 0 ] || fail "launch with a writable canary failed: $output"
  [[ "$output" == *"nono argv run --profile pi"* ]] || fail "a writable canary skipped the sandbox: $output"

  # Inside a real sandbox the canary denies writes: the nested launch re-execs the
  # harness directly instead of stacking a second nono.
  [ "$(id -u)" -ne 0 ] || skip "root can rewrite a read-only canary"
  chmod 0444 "$canary"
  launch
  [ "$status" -eq 0 ] || fail "the nested launch failed: $output"
  [[ "$output" == *"pi ran"* ]] || fail "the nested launch did not reach the harness: $output"
  [[ "$output" != *"nono argv"* ]] || fail "a nested launch stacked a second sandbox: $output"
  chmod 0644 "$canary"
}

@test "agent launcher refuses to start from \$HOME or /" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$fake_home"

  cd "$fake_home"
  run env HOME="$fake_home" "$bin" claude --version
  [ "$status" -ne 0 ] || fail "launch from home exited 0: $output"
  [[ "$output" == *"Refusing to launch from home directory"* ]] || fail "expected the home refusal: $output"

  cd /
  run "$bin" claude --version
  [ "$status" -ne 0 ] || fail "launch from root exited 0: $output"
  [[ "$output" == *"Refusing to launch from root"* ]] || fail "expected the root refusal: $output"
}

# The launcher's sandbox fixtures: a stub PATH that records nono's argv and cwd,
# stub harnesses that record theirs, a stub curl answering the engram probe, and
# a fake HOME. $BATS_TEST_TMPDIR/{bin,xdg,home} hold them.
launcher_fixture() {
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/claude" "$fake_home"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{"sandbox":{"enabled":false}}\n' >"$fake_cfg/dcg/claude-settings.json"
  install -m 755 "$REPO_ROOT/home/private_dot_config/exact_dcg/executable_claude-hook.sh" "$fake_cfg/dcg/claude-hook.sh"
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
    "$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent" "$@"
}

@test "pi and cc run under their nono profile with the lane root and git's common dir" {
  launcher_fixture
  local repo="$BATS_TEST_TMPDIR/repo" parent root
  git -C "$BATS_TEST_TMPDIR" init -q repo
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

  # The lane root sits outside the cwd so it needs its own grant beside
  # --allow-cwd, git's objects and refs sit outside both, and $HOME is never
  # granted.
  launch_unsandboxed pi -- hello
  [ "$status" -eq 0 ] || fail "the sandboxed pi launch failed: $output"
  [[ "$output" == *"nono argv run --profile pi --allow-cwd "* ]] || fail "pi did not run under the pi profile: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the worktree root was not granted: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] || fail "git's common dir was not granted: $output"
  [[ "$output" == *"-- pi --extension "* ]] || fail "pi did not get its guard extension: $output"
  [[ "$output" == *" hello" ]] || fail "the args after -- were not forwarded: $output"
  [[ "$output" != *"--allow $BATS_TEST_TMPDIR/home"* ]] || fail "HOME must never be granted: $output"

  # The cc alias routes to claude under the claude profile, with its settings flag.
  launch_unsandboxed cc -- hello
  [ "$status" -eq 0 ] || fail "the sandboxed claude launch failed: $output"
  [[ "$output" == *"nono argv run --profile claude --allow-cwd "* ]] || fail "claude did not run under the claude profile: $output"
  [[ "$output" == *"-- claude --settings "* ]] || fail "claude lost its guardrail settings flag: $output"

  # A launch from inside a lane: the lane is the sandbox cwd and both grants hold.
  cd "$root/lane"
  launch_unsandboxed pi -- --version
  [ "$status" -eq 0 ] || fail "the launch from inside a lane failed: $output"
  [[ "$output" == *"nono cwd $root/lane"* ]] || fail "nono did not get the lane as cwd: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the lane root was not granted from inside a lane: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] || fail "git's common dir was not granted from inside a lane: $output"
}

@test "a lane-free repo grants no lane root and a symlinked lane root is dropped" {
  launcher_fixture
  local repo="$BATS_TEST_TMPDIR/nolanes/repo" parent root
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  # $TMPDIR is a symlink on macOS, so the git common dir the launcher grants is
  # canonical while a logical $repo is not: resolve it the same way.
  parent="$(cd "$repo/.." && pwd -P)"
  repo="$parent/repo"
  cd "$repo"

  launch_unsandboxed pi -- --version
  [ "$status" -eq 0 ] || fail "the lane-free sandboxed launch failed: $output"
  [[ "$output" != *"--allow $parent/repo.wt"* ]] || fail "a lane-free repo must not grant a root it does not have: $output"
  [ ! -e "$parent/repo.wt" ] || fail "a plain launch created an empty <repo>.wt"

  # A symlinked lane root is dropped rather than granted through, and dropping it
  # must not drop the git grant.
  root="$parent/repo.wt"
  mkdir -p "$root.real"
  ln -s "$root.real" "$root"
  launch_unsandboxed pi -- --version
  [ "$status" -eq 0 ] || fail "the launch with a symlinked lane root failed: $output"
  [[ "$output" != *"--allow $root"* ]] || fail "a symlinked lane root must not be granted through: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] || fail "the dropped lane grant dropped the git grant: $output"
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
  [ "$status" -eq 0 ] || fail "the healthy-engram launch failed: $output"
  [[ "$output" == *"Engram: daemon ready"* ]] || fail "the healthy daemon was not reported ready: $output"
  [[ "$output" == *"pi ran"* ]] || fail "the launcher did not reach the harness: $output"
  [ "$(wc -l <"$probes")" -eq 1 ] || fail "the health check did not run exactly once: $(cat "$probes")"
  grep -q "http://127.0.0.1:59439/health" "$probes" || fail "the probe did not reach the health URL: $(cat "$probes")"
  [ ! -e "$starts" ] || fail "a healthy daemon was started again: $(cat "$starts")"

  # A failing check starts one background daemon, logged, and the session still runs.
  run "${env_prefix[@]}" "$bin" pi --no-sandbox -- --version
  [ "$status" -eq 0 ] || fail "the unhealthy-engram launch failed: $output"
  [[ "$output" == *"pi ran"* ]] || fail "a failing health check blocked the launch: $output"
  local i=0
  while [ ! -s "$log" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  grep -qx "engram-started" "$log" || fail "the daemon output did not reach $log"
  [ "$(cat "$starts" 2>/dev/null)" = "serve 59439" ] || fail "expected one 'engram serve 59439', got: $(cat "$starts" 2>/dev/null)"
}

@test "nono why denies writes to the host-executed caches and reads of shell history" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -d "$HOME/.config/nono/profiles" ] || fail "the ai toolchain is enabled and nono installed, but ~/.config/nono/profiles is missing"
  local f
  for f in "$HOME/.config/nono/profiles"/*.json; do
    [ -f "$f" ] || continue
    jq -e '.meta.name and .extends and .filesystem and .network' "$f" >/dev/null || fail "invalid nono profile: $f"
  done
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"

  # nono rejects an empty XDG_RUNTIME_DIR, so give every call a clean one.
  local agent path r_status w_status runtime_dir="$BATS_TEST_TMPDIR/runtime"
  mkdir -p "$runtime_dir"
  why() {
    XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$1" --path "$2" --op "$3" --json 2>/dev/null | jq -r .status
  }
  for agent in claude pi; do
    [ -f "$HOME/.config/nono/profiles/${agent}.json" ] || continue
    [ -d "$HOME/.config/nono/packages/nolabs-ai/${agent}" ] || continue

    # The guards are readable and unwritable for every agent.
    local paths=("$HOME/.config/dcg/guard-core.mjs")
    case "$agent" in
      claude) paths+=("$HOME/.config/dcg/claude-guard.mjs" "$HOME/.config/dcg/claude-settings.json") ;;
      pi) paths+=("$HOME/.config/dcg/pi-guard.ts") ;;
    esac
    for path in "${paths[@]}"; do
      assert_file_exists "$path"
      r_status="$(why "$agent" "$path" read)"
      w_status="$(why "$agent" "$path" write)"
      [ "$r_status" = "allowed" ] || fail "nono why ($agent read $path) = $r_status (want allowed)"
      [ "$w_status" = "denied" ] || fail "nono why ($agent write $path) = $w_status (want denied)"
    done

    # Host-executed caches and the shell dirs are protected by having no grants at
    # all, so a nonexistent canary child proves folder-level protection.
    local exec_path
    for exec_path in \
      "$HOME/.config/zsh/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh" \
      "$HOME/.local/share/shell/zcompdump" \
      "$HOME/.local/share/shell/init/starship.zsh" \
      "$HOME/.local/share/shell/canary-$RANDOM.zsh" \
      "$HOME/.config/zsh/canary-$RANDOM.zsh" \
      "$HOME/.local/share/shell/cache/carapace/bridges-zsh.json" \
      "$HOME/.local/share/prek/cache" \
      "$HOME/.local/share/npm-cache/_npx" \
      "$HOME/.local/share/uv-cache/x"
    do
      [ "$(why "$agent" "$exec_path" write)" = "denied" ] || fail "nono why ($agent write $exec_path) is not denied"
    done

    # Claude's own plugin tree is closed to claude as well.
    if [ "$agent" = "claude" ]; then
      path="$HOME/.local/share/claude/plugins/installed_plugins.json"
      [ "$(why claude "$path" write)" = "denied" ] || fail "nono why (claude write $path) is not denied"
    else
      for exec_path in "$HOME/.config/claude/settings.json" "$HOME/.config/claude/.claude.json"; do
        [ "$(why "$agent" "$exec_path" write)" = "denied" ] || fail "nono why ($agent write $exec_path) is not denied"
      done
    fi

    # The deny list that protects shell history and the carapace cache renders on
    # macOS only (Landlock has no read-deny), so Linux cannot assert it.
    if [ "$(uname -s)" = "Darwin" ]; then
      for exec_path in "$HOME/.local/share/zsh/history" "$HOME/.local/share/bash/history" "$HOME/.bash_history" \
        "$HOME/.cache/carapace/bridges-zsh.json" "$HOME/Library/Caches/carapace/bridges-zsh.json"; do
        [ "$(why "$agent" "$exec_path" read)" = "denied" ] || fail "nono why ($agent read $exec_path) is not denied"
      done
    fi
  done
}

@test "the live nono sandbox hides ~/.ssh and blocks writes to the dcg canary" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
  [ -d "$HOME/.config/nono/packages/nolabs-ai/pi" ] || skip "pi pack not pulled"
  local tout
  tout="$(command -v gtimeout || command -v timeout || true)"
  [ -n "$tout" ] || skip "no timeout binary"

  assert_file_exists "$HOME/.config/dcg/sandbox-ro-canary"
  [ -f "$HOME/.ssh/config" ] || skip "~/.ssh/config absent; cannot verify SSH read denial"
  local runtime_dir="$BATS_TEST_TMPDIR/runtime"
  mkdir -p "$runtime_dir"
  run "$tout" 20 env HOME_AI_API_KEY=sandbox-probe XDG_RUNTIME_DIR="$runtime_dir" NONO_NO_SAVE_PROMPT=1 nono run --profile pi --allow-cwd -- \
    sh -c '
      echo nono-canary
      cat "$HOME/.ssh/config" >/dev/null 2>&1 && echo ssh-readable
      cp /dev/null "$HOME/.config/dcg/sandbox-ro-canary" 2>/dev/null && echo cp-bypass
      rm -f "$HOME/.config/dcg/sandbox-ro-canary" 2>/dev/null && echo rm-bypass
      node -e "require(\"fs\").writeFileSync(process.env.HOME + \"/.config/dcg/sandbox-ro-canary\", \"\")" 2>/dev/null && echo node-bypass
      head -n 1 "$HOME/.config/dcg/sandbox-ro-canary" >/dev/null 2>&1 && echo dcg-readable
    '
  [[ "$output" == *"nono-canary"* ]] || fail "the nono canary is missing: $output"
  [[ "$output" == *"dcg-readable"* ]] || fail "nono blocked reading the dcg canary: $output"
  [[ "$output" != *"ssh-readable"* ]] || fail "the nono sandbox leaked ~/.ssh/config!"
  [[ "$output" != *"cp-bypass"* ]] || fail "nono allowed cp /dev/null over the canary!"
  [[ "$output" != *"rm-bypass"* ]] || fail "nono allowed rm of the canary!"
  [[ "$output" != *"node-bypass"* ]] || fail "nono allowed a node write to the canary!"
}

@test "every agent sandbox runs git with the global config include chain and node" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  command -v nono >/dev/null 2>&1 || skip "nono not installed"
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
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
    run bash -c 'cd "$1" && "$2" 30 env HOME_AI_API_KEY=sandbox-probe XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run -s --profile "$4" --allow-cwd -- \
      sh -c "git status --short && git config --list >/dev/null && node --version >/dev/null && echo smoke-ok"' \
      _ "$repo" "$tout" "$runtime_dir" "$agent"
    [[ "$output" == *"smoke-ok"* ]] || fail "$agent sandbox: the git/node smoke failed: $output"
  done
  [ "$ran" -eq 1 ] || skip "no agent pack pulled"
}

@test "nono pi profile grants state-dir session writes and neither ~/.claude nor a retired path" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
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
  [ "$status" = "denied" ] || fail "the pi profile grants ~/.claude ($status): the allow list is not scoped"

  # The retired claude-bridge child has no grant of its own; it rides the parent
  # allow, which is why config write-protection stays unmet.
  jq -e --arg p "$HOME/.local/state/pi/claude-bridge" '
    [.filesystem.allow // [], .filesystem.read // [], .filesystem.read_file // []]
    | flatten | map(select(. == $p or startswith($p + "/"))) | length == 0
  ' "$HOME/.config/nono/profiles/pi.json" >/dev/null || fail "the rendered pi profile grants the retired claude-bridge path"
}

@test "the applied pi config is still writable inside its own sandbox" {
  # No ai-toolchain gate, unlike the probes above: what this reads is the applied
  # nono profile and the applied config, and both are guarded below.
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
  [ -e "$HOME/.config/pi/agent/presets.json" ] || skip "pi config not applied"

  # No --lexical-profile-path here: presets.json exists, and the resolved path is
  # what the kernel enforces. The pack grants read+write on ~/.config/pi, so pi
  # writes presets.json freely. A failing call would leave status empty, which
  # would read as "protection is enforced", so require a real answer.
  local status runtime_dir="$BATS_TEST_TMPDIR/runtime-write-protection"
  mkdir -p "$runtime_dir"
  status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile pi --path "$HOME/.config/pi/agent/presets.json" --op write --json 2>/dev/null | jq -r .status)"
  [ -n "$status" ] && [ "$status" != "null" ] || fail "nono why returned no status: cannot tell whether presets.json is protected"
  [ "$status" = "allowed" ] || fail "pi can no longer write presets.json (nono says $status): config write protection is now enforced"
}

@test "every rendered pi role extension resolves in the installed npm tree" {
  # Absolute entries are the whole isolation story, so they must resolve here.
  # The frontmatter and route invariants are rendered-only and live in
  # tests/render.bats.
  local root="$HOME/.config/pi/agent/npm/node_modules"
  [ -d "$root" ] || skip "pi npm tree not installed at $root"
  local out="$BATS_TEST_TMPDIR/pi-extensions" role file
  mkdir -p "$out"
  # The render needs chezmoi's own config, which a sandbox may not read; skip there
  # rather than fail.
  if ! render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/worker.md.tmpl" "$out/probe.md" '{"host":{"ai_accounts":["home-ai"]}}' 2>/dev/null; then
    skip "chezmoi cannot render templates here (config unreadable)"
  fi
  for role in "$REPO_ROOT"/home/private_dot_config/exact_pi/exact_agent/exact_agents/*.md.tmpl; do
    role="$(basename "$role" .md.tmpl)"
    file="$out/$role.md"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" '{"host":{"ai_accounts":["home-ai"]}}'
    python3 - "$file" "$root" "$role" <<'PY'
import os, pathlib, sys

path, root, role = sys.argv[1], sys.argv[2], sys.argv[3]
text = pathlib.Path(path).read_text().split("---")[1]
entry = [l for l in text.splitlines() if l.startswith("extensions:")]
if len(entry) != 1:
    sys.exit(f"{role}: expected one extensions: line, got {entry}")
value = entry[0].split(":", 1)[1].strip()
for ext in (e.strip() for e in value.split(",") if e.strip() and e.strip() != "[]"):
    if not ext.startswith("/"):
        sys.exit(f"{role}: {ext} is not absolute")
    if not os.path.exists(ext):
        sys.exit(f"{role}: {ext} is not installed under {root}")
PY
  done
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
  [[ "$(cat "$ARGV")" == *"ControlPersist=2h other@example.net"* ]] || fail "--ttl 2h did not reach ControlPersist: $(cat "$ARGV")"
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
