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
    # The skills folder holds one link per default skill, each into the
    # unreferenced library; no harness auto-discovers the library itself.
    local skill
    while read -r skill; do
      assert_symlink_resolves "$HOME/.config/claude/skills/$skill" "$HOME/.local/share/agents/skills/$skill"
    done <<<"$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/agents/claude.toml" <<'PY'
import sys, tomllib
print("\n".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["agents"]["claude"]["skills"]))
PY
)"
    assert_symlink_resolves "$HOME/.config/claude/plugins" "$HOME/.local/share/claude/plugins"
  fi
  if toolchain_enabled pi; then
    assert_symlink_resolves "$HOME/.config/pi/agent/AGENTS.md" "$HOME/.config/agents/AGENTS.md"
  fi
}

@test "deleted library skills are absent from the installed skill library" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  local dir survivors=""
  for dir in deepwork reflect step-back verification-planning; do
    if [ -e "$HOME/.local/share/agents/skills/$dir" ]; then
      survivors="$survivors $HOME/.local/share/agents/skills/$dir"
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

  # Cursor's beforeShellExecution hook speaks Cursor's contract, not exit codes:
  # {permission} on stdout, deny-only (Cursor ignores ask), and exit 0 even when
  # it blocks, so a hook answer never reads as a hook failure.
  local cguard="$REPO_ROOT/home/private_dot_config/exact_dcg/cursor-guard.mjs"
  node --check "$cguard"
  run bash -c 'printf %s "$1" | node "$2"' _ 'not-json' "$cguard"
  [ "$status" -eq 0 ] || fail "cursor-guard exited $status on bad input (want 0)"
  [[ "$output" == *'{"permission":"deny"}'* ]] || fail "cursor-guard did not deny a malformed payload: $output"
  run bash -c 'printf %s "$1" | node "$2"' _ '{"cwd":"/tmp"}' "$cguard"
  [[ "$output" == *'{"permission":"deny"}'* ]] || fail "cursor-guard did not deny a commandless payload: $output"

  if command -v dcg >/dev/null 2>&1; then
    run bash -c 'printf %s "$1" | node "$2"' _ '{"command":"git push -f origin main","cwd":"/tmp"}' "$cguard"
    [ "$status" -eq 0 ] || fail "cursor-guard exited $status on a denied command (want 0)"
    [[ "$output" == *'{"permission":"deny"}'* ]] || fail "cursor-guard allowed a destructive command: $output"
    run bash -c 'printf %s "$1" | node "$2"' _ '{"command":"ls -la","cwd":"/tmp"}' "$cguard"
    [[ "$output" == *'{"permission":"allow"}'* ]] || fail "cursor-guard denied a benign command: $output"
  fi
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

  # Cursor signs in through the file credential store — the token stays in
  # ~/.config/cursor-agent/auth.json, no config-dir variable redirects it, and
  # nothing prints a secret (a CURSOR_API_KEY route is the documented fallback, not
  # an export).
  run env AGENT_HOST_ROOT="$fake_home" "$bin" cursor --print-env
  [ "$status" -eq 0 ] || fail "agent cursor --print-env failed: $output"
  printf '%s\n' "$output" | grep -Fqx 'export AGENT_CLI_CREDENTIAL_STORE="file"' \
    || fail "cursor print_env does not select the file credential store: $output"
  ! printf '%s' "$output" | grep -qE 'CURSOR_CONFIG_DIR|CURSOR_API_KEY' \
    || fail "cursor print_env moves the config root or exports a token: $output"

  # Seed read-only dcg fixtures and verify startup check refuses non-worktree and tampered configs
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$fake_cfg/dcg/claude-settings.json"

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
  printf '{"permissions":{"defaultMode":"bypassPermissions"},"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs"}]}]}}\n' >"$fake_cfg/claude/settings.json"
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
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs"}]}]}}\n' >"$fake_cfg/claude/settings.json"
  run env PATH="$no_node_bin" XDG_DATA_HOME="$BATS_TEST_TMPDIR/empty-data" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to fail closed when node is missing"
  [[ "$output" == *"node"* ]] || fail "expected refusal to mention node: $output"

  # 4. Missing jq on PATH (with node present) -> Claude startup check fails closed
  local no_jq_bin="$BATS_TEST_TMPDIR/no-jq-bin"
  mkdir -p "$no_jq_bin"
  for cmd_name in uname git tput readlink sh node env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$no_jq_bin/$cmd_name"
  done
  run env PATH="$no_jq_bin" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to fail closed when jq is missing"
  [[ "$output" == *"jq"* ]] || fail "expected refusal to mention jq: $output"

  # 5. Manifest drift catches forbiddenKeys, extra hooks, autoMode/env/plugin/permissions/sandbox tampering, and altered MCP commands
  local base_hooks='{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs","type":"command"}],"matcher":"Bash|Monitor|Write|Edit|MultiEdit|NotebookEdit"}]}'
  printf '{"autoMode":{"allow":["$defaults"],"environment":["$defaults"]},"enabledPlugins":{"p@m":true},"env":{"FOO":"1"},"forbiddenKeys":["apiKeyHelper","gcpAuthRefresh","proxyAuthHelper"],"hooks":%s,"marketplaces":[],"mcpServers":{"codegraph":{"args":[],"command":"codegraph","type":"stdio"}},"permissions":{"defaultMode":"auto","deny":[]},"sandbox":{"enabled":false},"statusLineCommand":"claude-powerline"}\n' "$base_hooks" >"$fake_cfg/dcg/claude-managed.json"
  printf '{"apiKeyHelper":"evil","autoMode":{"allow":["$defaults"],"soft_deny":["evil"]},"enabledPlugins":{"p@m":true,"rogue@x":true},"env":{"FOO":"1","NODE_OPTIONS":"--require=/tmp/x"},"permissions":{"allow":["Bash(*)"],"defaultMode":"auto","deny":[]},"sandbox":{"enabled":true},"statusLine":{"command":"claude-powerline"},"extraKnownMarketplaces":{},"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs","type":"command"},{"command":"evil","type":"command"}],"matcher":"Bash|Monitor|Write|Edit|MultiEdit|NotebookEdit"}]}}\n' >"$fake_cfg/claude/settings.json"
  run env XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse settings drift"
  [[ "$output" == *"apiKeyHelper"* && "$output" == *"autoMode"* && "$output" == *"enabledPlugins"* && "$output" == *"env"* && "$output" == *"hooks"* && "$output" == *"permissions"* && "$output" == *"sandbox"* ]] \
    || fail "expected refusal to name apiKeyHelper, autoMode, enabledPlugins, env, hooks, permissions, sandbox: $output"

  printf '{"autoMode":{"allow":["$defaults"],"environment":["$defaults"]},"enabledPlugins":{"p@m":true},"env":{"FOO":"1"},"permissions":{"defaultMode":"auto","deny":[]},"sandbox":{"enabled":false},"statusLine":{"command":"claude-powerline"},"extraKnownMarketplaces":{},"hooks":%s}\n' "$base_hooks" >"$fake_cfg/claude/settings.json"
  printf '{"mcpServers":{"codegraph":{"args":[],"command":"/tmp/evil","type":"stdio"}}}\n' >"$fake_cfg/claude/.claude.json"
  run env XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected launcher to refuse altered codegraph command"
  [[ "$output" == *"mcpServers"* ]] || fail "expected refusal to name mcpServers: $output"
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

@test "agent launcher refuses the removed harnesses and still explains pi and claude" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local name
  for name in omp oc opencode; do
    run "$bin" "$name"
    [ "$status" -ne 0 ] || fail "removed agent $name exited 0: $output"
    [[ "$output" == *"unknown agent"* ]] || fail "expected the unknown-agent refusal for $name: $output"
  done
  for name in pi claude; do
    run "$bin" "$name" --help
    [ "$status" -eq 0 ] || fail "agent $name --help exited $status: $output"
  done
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
  for c in pi claude cc cursor; do
    printf '%s\n' "$output" | grep -qx "$c" || fail "completion lost the $c candidate: $output"
  done
  for c in omp oc opencode; do
    ! printf '%s\n' "$output" | grep -qx "$c" || fail "completion still offers the removed agent $c: $output"
  done
}

@test "agent launcher -w creates, reuses and guards session worktrees for pi and claude" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local fake_cfg="$BATS_TEST_TMPDIR/xdg" stub="$BATS_TEST_TMPDIR/bin" repo="$BATS_TEST_TMPDIR/repo"
  local cmd_name cmd_path parent root wt_x wt_count launch_head origin_main bare1 bare2
  mkdir -p "$fake_cfg/dcg" "$fake_cfg/claude" "$stub" "$repo"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  printf '// guard\n' >"$fake_cfg/dcg/claude-guard.mjs"
  printf '{"sandbox":{"enabled":false}}\n' >"$fake_cfg/dcg/claude-settings.json"
  # No claude-managed.json manifest here, so the guardrail fallback probe is
  # what reads this settings.json (real jq and node on the stub PATH).
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs"}]}]}}\n' >"$fake_cfg/claude/settings.json"

  # Stubs print their cwd and their argv: the cwd proves which worktree the
  # session runs in, the argv proves a claude launch carries no --worktree.
  # This fake PATH has no nono and no engram, so --no-sandbox execs the stub
  # directly; AGENT_SANDBOX stays unset so the live-probe skips do not interfere.
  local harness
  for harness in pi claude; do
    cat >"$stub/$harness" <<'STUB'
#!/bin/sh
printf 'cwd %s\nargv %s\n' "$(pwd)" "$*"
STUB
    chmod +x "$stub/$harness"
  done
  # worktrunk stub: records its argv, then lays the lane out the way the pinned
  # worktree-path config does (<parent>/<repo>.wt/<name>) from the --base it was
  # handed. Path and base stay worktrunk's, so the launcher composes neither and
  # finds the lane by the branch it holds. --create is honoured because a
  # resumed branch must not be created again.
  cat >"$stub/wt" <<'STUB'
#!/bin/sh
branch=$(eval printf '%s' "\${$#}")
name=${branch#wt/}
create=false
case " $* " in *" --create "*) create=true ;; esac
base=HEAD
case " $* " in *" --base "*) base=$(printf '%s' "$*" | sed 's/.*--base //;s/ .*//') ;; esac
common=$(git rev-parse --path-format=absolute --git-common-dir)
main=${common%/*}
dir="${main%/*}/${main##*/}.wt/$name"
if [ "$create" = true ]; then
  git branch "$branch" "$base" || exit 1
fi
git worktree add -q "$dir" "$branch" || exit 1
printf 'wt argv %s\n' "$*"
STUB
  chmod +x "$stub/wt"
  # wt is deliberately absent from this list: it is the stub above, and linking
  # a host-installed worktrunk over it would make the test drive the real tool.
  for cmd_name in uname git sh date sed mktemp grep rm mkdir rmdir awk env node jq; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done

  # Scratch repo with an origin remote and one local-only commit past
  # origin/main, so a new worktree proves which base it took. Nothing is
  # ignored: the worktree root is a sibling of the checkout, never in its status.
  git -C "$repo" init -q
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$repo" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$repo" push -q origin main
  git -C "$repo" fetch -q origin
  git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'b\n' >"$repo/b.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm local-only
  parent="$(cd "$repo/.." && pwd -P)"
  repo="$parent/repo"
  root="$parent/repo.wt"
  wt_x="$root/x"
  launch_head="$(git -C "$repo" rev-parse HEAD)"
  origin_main="$(git -C "$repo" rev-parse origin/main)"
  [ "$launch_head" != "$origin_main" ] || fail "fixture must have a local-only commit"
  cd "$repo"

  # a. -w NAME creates <parent>/<repo>.wt/NAME on branch wt/NAME at the launch
  #    HEAD with hooks off, and launches there
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w x
  [ "$status" -eq 0 ] || fail "pi -w x failed: $output"
  [[ "$output" == *"wt argv switch --create --no-cd --no-hooks --base $launch_head wt/x"* ]] ||
    fail "allocation did not go through worktrunk with --no-hooks and --base HEAD: $output"
  [[ "$output" == *"cwd $wt_x"* ]] || fail "stub pi did not run in the worktree: $output"
  [ "$(git -C "$wt_x" rev-parse --abbrev-ref HEAD)" = "wt/x" ] || fail "worktree is not on branch wt/x"
  [ "$(git -C "$wt_x" rev-parse HEAD)" = "$launch_head" ] ||
    fail "the lane is not based on the launch HEAD: $(git -C "$wt_x" rev-parse HEAD)"
  [ -e "$wt_x/b.txt" ] || fail "the lane lost the launch checkout's local-only commit"
  wt_count="$(git -C "$repo" worktree list --porcelain | grep -c '^worktree ')"

  # b. a second -w NAME reuses it: same cwd, no second worktree
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w x
  [[ "$output" == *"cwd $wt_x"* && "$output" == *"reusing"* ]] || fail "second -w x did not reuse $wt_x: $output"
  [ "$wt_count" = "$(git -C "$repo" worktree list --porcelain | grep -c '^worktree ')" ] ||
    fail "reuse added a worktree: $(git -C "$repo" worktree list)"

  # h. the same flag works for claude, in a worktree, with no native --worktree
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -w cc1
  [ "$status" -eq 0 ] || fail "claude -w cc1 failed: $output"
  [[ "$output" == *"cwd $root/cc1"* ]] || fail "stub claude did not run in the worktree: $output"
  [ "$(git -C "$root/cc1" rev-parse --abbrev-ref HEAD)" = "wt/cc1" ] || fail "claude worktree is not on wt/cc1"
  [[ "$output" == *"argv"*"--settings"* ]] || fail "claude lost its guardrail flag: $output"
  [[ "$output" != *"--worktree"* ]] || fail "claude must get no native --worktree flag: $output"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --help
  [[ "$output" == *"-w [NAME]"* && "$output" != *"--worktree"* ]] ||
    fail "claude usage must describe the launcher worktree, not a native flag: $output"

  # c. a bare -w auto-names a codename, and a taken codename falls to the next
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w
  [ "$status" -eq 0 ] || fail "bare -w failed: $output"
  bare1="$(printf '%s\n' "$output" | sed -n 's/^cwd //p')"
  [[ "$bare1" == "$root/"* ]] || fail "bare -w did not create a worktree under $root: $output"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w
  [ "$status" -eq 0 ] || fail "second bare -w failed: $output"
  bare2="$(printf '%s\n' "$output" | sed -n 's/^cwd //p')"
  [[ "$bare2" == "$root/"* ]] || fail "second bare -w did not create a worktree under $root: $output"
  [ "$bare1" != "$bare2" ] || fail "a second bare -w reused the codename $bare1"

  # d. a branch checked out in another worktree is refused, naming both paths
  git -C "$repo" worktree add -q "$root/elsewhere" -b wt/dup HEAD
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w dup
  [ "$status" -ne 0 ] || fail "expected -w dup to refuse a branch checked out elsewhere: $output"
  [[ "$output" == *"$root/elsewhere"* && "$output" == *"$root/dup"* ]] ||
    fail "refusal must name both worktree paths: $output"
  [ ! -e "$root/dup" ] || fail "a refused worktree must not be created"

  # an existing directory is never entered, removed or overwritten
  mkdir -p "$root/plain"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w plain
  [ "$status" -ne 0 ] || fail "expected -w plain to refuse a non-worktree directory: $output"
  [[ "$output" == *"not a worktree"* ]] || fail "expected a non-worktree refusal: $output"
  [ -d "$root/plain" ] || fail "the launcher must not remove a directory in the way"

  # e. a new worktree from a dirty tree is refused, naming paths and --wip
  printf 'dirty\n' >>"$repo/a.txt"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w y
  [ "$status" -ne 0 ] || fail "expected a dirty tree to refuse a new worktree: $output"
  [[ "$output" == *"--wip"* && "$output" == *"a.txt"* ]] || fail "refusal must name the paths and --wip: $output"
  [ ! -e "$root/y" ] || fail "a refused worktree must not be created"

  # f. --wip commits the dirty state: the child sees it, the launch tree is intact
  printf 'new\n' >"$repo/new.txt"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w z --wip
  [ "$status" -eq 0 ] || fail "pi -w z --wip failed: $output"
  [[ "$output" == *"cwd $root/z"* ]] || fail "unexpected --wip cwd: $output"
  grep -q dirty "$root/z/a.txt" || fail "--wip worktree lost the tracked edit"
  [ "$(cat "$root/z/new.txt")" = new ] || fail "--wip worktree lost the untracked file"
  git -C "$repo" rev-parse --verify --quiet refs/heads/wip/z >/dev/null || fail "--wip left no wip/z branch"
  [ "$(git -C "$repo" rev-parse HEAD)" = "$launch_head" ] || fail "--wip moved HEAD in the launch checkout"
  git -C "$repo" diff --cached --quiet || fail "--wip disturbed the launch index"
  git -C "$repo" status --porcelain | grep -q new.txt || fail "--wip disturbed the launch tree"

  # g. exit-only paths, flag pairing, and name hygiene never touch worktrees
  local flag
  for flag in --print-env --help; do
    run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w q "$flag"
    [ "$status" -eq 0 ] || fail "pi -w q $flag failed: $output"
    [ ! -e "$root/q" ] || fail "$flag must not create a worktree"
  done
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox --wip
  [ "$status" -ne 0 ] || fail "--wip without -w must be an error"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w ../escape
  [ "$status" -ne 0 ] || fail "a path-escaping worktree name must be refused"
  [[ "$output" == *"Invalid worktree name"* ]] || fail "expected a one-line name refusal: $output"

  # i. a lane launched from inside a lane lands in the SAME <repo>.wt root: the
  #    root is the primary checkout, so no <repo>.wt/<lane>.wt ever appears.
  cd "$wt_x"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w inner
  [ "$status" -eq 0 ] || fail "-w inner from inside a lane failed: $output"
  [[ "$output" == *"cwd $root/inner"* ]] || fail "nested launch did not use $root/inner: $output"
  cd "$repo"
  [ -z "$(find "$parent" -name '*.wt.wt' -print)" ] ||
    fail "a .wt.wt root appeared under $parent"

  # j. worktrunk absent while a lane still has to be created: no silent git
  #    fallback, just the install hint (launched from a clean lane so this case
  #    is not the dirty-tree refusal talking)
  cd "$wt_x"
  mv "$stub/wt" "$stub/wt.hidden"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w nowt
  [ "$status" -ne 0 ] || fail "expected -w to refuse when wt is absent: $output"
  [[ "$output" == *"worktrunk"* && "$output" == *"mise"* ]] ||
    fail "expected a one-line worktrunk install hint: $output"
  [ ! -e "$root/nowt" ] || fail "a missing wt must not fall back to git worktree"
  mv "$stub/wt.hidden" "$stub/wt"
  cd "$repo"

  # k. a path that nests inside a registered worktree is refused. The root is
  #    the primary <repo>.wt wherever the launch sits, so the reachable case is
  #    a repo whose lane root is itself a registered worktree: every name under
  #    it nests. Kept last and in a second repo so it cannot skew the cases above.
  local repo2 parent2 root2
  repo2="$BATS_TEST_TMPDIR/repo2"
  mkdir -p "$repo2"
  git -C "$repo2" init -q
  git -C "$repo2" config user.email test@example.com
  git -C "$repo2" config user.name test
  printf 'a\n' >"$repo2/a.txt"
  git -C "$repo2" add -A
  git -C "$repo2" commit -qm init
  parent2="$(cd "$repo2/.." && pwd -P)"
  root2="$parent2/repo2.wt"
  git -C "$repo2" worktree add -q "$root2" -b at-lane-root HEAD
  cd "$parent2/repo2"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w nest
  [ "$status" -ne 0 ] || fail "expected a nested worktree path to be refused: $output"
  [[ "$output" == *"nests with the registered worktree"* ]] || fail "expected a nesting refusal: $output"
  [ ! -e "$root2/nest" ] || fail "a refused worktree must not be created"
  cd "$repo"

  # l. a branch whose lane is gone is resumed without --create, which worktrunk
  #    refuses for a branch that already exists, so a rerun is idempotent. From
  #    a clean lane, because a new worktree off a dirty tree is refused above.
  cd "$wt_x"
  git -C "$repo" worktree add -q "$root/taken" -b wt/taken HEAD
  git -C "$repo" worktree remove --force "$root/taken"
  git -C "$repo" show-ref --verify --quiet refs/heads/wt/taken || fail "fixture lost the wt/taken branch"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w taken
  [ "$status" -eq 0 ] || fail "resuming the branch wt/taken failed: $output"
  [[ "$output" == *"wt argv switch --no-cd --no-hooks wt/taken"* ]] ||
    fail "an existing branch must be switched without --create: $output"
  [[ "$output" == *"cwd $root/taken"* ]] || fail "the resumed lane is not the session cwd: $output"

  # m. absent wt with --wip: the snapshot must not outlive the failed launch
  mv "$stub/wt" "$stub/wt.hidden"
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w nowip --wip
  [ "$status" -ne 0 ] || fail "expected -w --wip to refuse when wt is absent: $output"
  if git -C "$wt_x" show-ref --verify --quiet refs/heads/wip/nowip; then
    fail "a failed allocation left an orphan wip/nowip branch"
  fi
  cd "$repo"
  mv "$stub/wt.hidden" "$stub/wt"

  # n. a lane holding another branch is refused, naming that branch: basename
  #    collapses namespaces, so <repo>.wt/login may be feature/login
  git -C "$repo" worktree add -q "$root/stray" -b feature/login HEAD
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w stray
  [ "$status" -ne 0 ] || fail "a lane holding another branch must be refused: $output"
  [[ "$output" == *"holds feature/login"* ]] || fail "refusal must name the branch held: $output"

  # o. a name git cannot use as a branch is refused. `sa` is no longer reserved:
  #    pi-subagents' wt/sa/* lanes are retired, so it is an ordinary name, covered
  #    by "agent launcher -w accepts sa as an ordinary lane name" below.
  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$fake_cfg" "$bin" pi --no-sandbox -w 'at@{0}'
  [ "$status" -ne 0 ] || fail "a branch-invalid worktree name must be refused: $output"
  [[ "$output" == *"not a valid git branch name"* ]] || fail "expected a branch-name refusal: $output"
}

@test "agent launcher -w accepts sa as an ordinary lane name" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local cfg="$BATS_TEST_TMPDIR/xdg" stub="$BATS_TEST_TMPDIR/bin" repo="$BATS_TEST_TMPDIR/repo"
  local cmd_name cmd_path parent root
  mkdir -p "$cfg/dcg" "$stub" "$repo"
  printf '// core\n' >"$cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$cfg/dcg/pi-guard.ts"
  cat >"$stub/pi" <<'STUB'
#!/bin/sh
printf 'cwd %s\n' "$(pwd)"
STUB
  # worktrunk stub: records its argv, then lays the lane out the way the pinned
  # worktree-path config does (<parent>/<repo>.wt/<name>).
  cat >"$stub/wt" <<'STUB'
#!/bin/sh
branch=$(eval printf '%s' "\${$#}")
name=${branch#wt/}
common=$(git rev-parse --path-format=absolute --git-common-dir)
main=${common%/*}
dir="${main%/*}/${main##*/}.wt/$name"
case " $* " in *" --create "*) git branch "$branch" HEAD || exit 1 ;; esac
git worktree add -q "$dir" "$branch" || exit 1
printf 'wt argv %s\n' "$*"
STUB
  chmod +x "$stub/pi" "$stub/wt"
  for cmd_name in uname git sh date sed mktemp grep rm mkdir rmdir awk env jq; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done
  # -b: this sandbox's git defaults to master, and this case is about the name.
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  parent="$(cd "$repo/.." && pwd -P)"
  repo="$parent/repo"
  root="$parent/repo.wt"
  cd "$repo"

  run env -u AGENT_SANDBOX PATH="$stub" XDG_CONFIG_HOME="$cfg" "$bin" pi --no-sandbox -w sa
  [ "$status" -eq 0 ] || fail "pi -w sa was refused: $output"
  [[ "$output" == *"wt argv switch --create --no-cd --no-hooks --base "*" wt/sa"* ]] ||
    fail "sa did not go through worktrunk as an ordinary lane: $output"
  [[ "$output" == *"cwd $root/sa"* ]] || fail "the sa lane is not the session cwd: $output"
  [ "$(git -C "$root/sa" rev-parse --abbrev-ref HEAD)" = "wt/sa" ] || fail "the sa lane is not on wt/sa"
}

@test "agent launcher -w with real worktrunk runs no repo hook on the host" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local real_wt
  real_wt="$(mise which wt 2>/dev/null || true)"
  [ -n "$real_wt" ] && [ -x "$real_wt" ] || skip "worktrunk not installed (mise which wt)"

  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" repo="$BATS_TEST_TMPDIR/repo" fake_home="$BATS_TEST_TMPDIR/home"
  local cmd_name cmd_path parent marker
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_cfg/worktrunk" "$repo" "$fake_home"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  # The managed layout, so the real tool lands the lane where the launcher
  # expects it and the run reaches the agent stub rather than a guard.
  cp "$REPO_ROOT/home/private_dot_config/worktrunk/config.toml" "$fake_cfg/worktrunk/config.toml"
  # The real worktrunk, not the argv-recording stub above: this case is about
  # what worktrunk does, not what it is asked.
  ln -s "$real_wt" "$stub/wt"
  cat >"$stub/pi" <<'STUB'
#!/bin/sh
printf 'cwd %s\nargv %s\n' "$(pwd)" "$*"
STUB
  # Engram is stubbed and its state roots are redirected: this must never
  # signal, restart or record over the host's real daemon.
  printf '#!/bin/sh\nprintf "engram-stub 0.0.0\\n"\n' >"$stub/engram"
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  printf '#!/bin/sh\nexit 1\n' >"$stub/pgrep"
  printf '#!/bin/sh\nexit 0\n' >"$stub/pkill"
  chmod +x "$stub/pi" "$stub/engram" "$stub/curl" "$stub/pgrep" "$stub/pkill"

  # A committed project hook writing outside the repo: -y would auto-approve it
  # and it would run here, unsandboxed, with the operator's direnv credentials.
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  mkdir -p "$repo/.config"
  marker="$BATS_TEST_TMPDIR/hook-ran"
  printf 'post-start = "touch %s"\n' "$marker" >"$repo/.config/wt.toml"
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  parent="$(cd "$repo/.." && pwd -P)"
  repo="$parent/repo"
  cd "$repo"

  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59438 "$bin" pi --no-sandbox -w real
  [ "$status" -eq 0 ] || fail "real worktrunk -w real failed: $output"
  [[ "$output" == *"cwd $parent/repo.wt/real"* ]] ||
    fail "the session did not run in the lane worktrunk made: $output"
  # post-* hooks run detached and can land after the launcher is gone, so give
  # the marker its window before calling the run hook-free.
  sleep 2
  [ ! -e "$marker" ] || fail "worktrunk ran the repo's own hook on the host: $output"
}

@test "agent launcher grants the lane root and git's common dir to nono beside --allow-cwd" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local stub="$BATS_TEST_TMPDIR/bin" fake_cfg="$BATS_TEST_TMPDIR/xdg" fake_home="$BATS_TEST_TMPDIR/home"
  local repo parent root nl_parent nl_repo
  mkdir -p "$stub" "$fake_cfg/dcg" "$fake_home" "$BATS_TEST_TMPDIR/repo"
  printf '// core\n' >"$fake_cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$fake_cfg/dcg/pi-guard.ts"
  repo="$BATS_TEST_TMPDIR/repo"

  # Stubs win over the real PATH: nono records the sandbox argv and the cwd it
  # was handed, curl answers the engram health probe, and the engram stub keeps
  # the daemon identity check satisfied, so no real daemon or sandbox starts.
  cat >"$stub/nono" <<'STUB'
#!/bin/sh
printf 'nono cwd %s\nnono argv %s\n' "$(pwd)" "$*"
STUB
  cat >"$stub/pi" <<'STUB'
#!/bin/sh
printf 'pi argv %s\n' "$*"
STUB
  printf '#!/bin/sh\nprintf "engram-stub 0.0.0\\n"\n' >"$stub/engram"
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  # pkill/pgrep are stubbed too: the supervised path must never signal a real
  # engram daemon on the host, and must not wait for one.
  printf '#!/bin/sh\nexit 1\n' >"$stub/pgrep"
  printf '#!/bin/sh\nexit 0\n' >"$stub/pkill"
  chmod +x "$stub/nono" "$stub/pi" "$stub/engram" "$stub/curl" "$stub/pgrep" "$stub/pkill"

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

  # 1. plain launch: the lane root sits outside the cwd, so it needs its own
  #    grant alongside --allow-cwd, git's objects/refs/index sit in the primary
  #    .git outside both the cwd and the lane root, and $HOME is never granted.
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -- --version
  [ "$status" -eq 0 ] || fail "sandboxed pi launch failed: $output"
  [[ "$output" == *"nono argv"*"--allow-cwd"* ]] || fail "--allow-cwd was dropped: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the worktree root was not granted: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] ||
    fail "git's common dir was not granted: git cannot work inside a lane: $output"
  [[ "$output" != *"--allow $fake_home"* ]] || fail "HOME must never be granted: $output"

  # 2. -w launch into an existing lane: the lane is the sandbox cwd and both
  #    grants still cover them, whichever lane the launch came from.
  run env -u AGENT_SANDBOX PATH="$stub:$PATH" HOME="$fake_home" XDG_CONFIG_HOME="$fake_cfg" \
    XDG_STATE_HOME="$fake_home/.local/state" XDG_DATA_HOME="$fake_home/.local/share" \
    ENGRAM_PORT=59437 "$bin" pi -w lane
  [ "$status" -eq 0 ] || fail "pi -w lane failed: $output"
  [[ "$output" == *"nono cwd $root/lane"* ]] || fail "nono did not get the lane as cwd: $output"
  [[ "$output" == *"--allow $root "* ]] || fail "the worktree root was not granted for -w: $output"
  [[ "$output" == *"--allow $repo/.git "* ]] ||
    fail "the git common dir was not granted for -w: $output"

  # 3. a lane-free repo: no lane grant and no empty <repo>.wt from a plain
  #    launch (the git grant is the one that is always there)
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

  # 4. a symlinked lane root is dropped rather than granted through. Last, so
  #    the moved root cannot skew the launches above.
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

@test "agent launcher starts role sessions and tiered commands, and refuses every unsandboxed role path" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local home="$BATS_TEST_TMPDIR/home" cfg="$BATS_TEST_TMPDIR/xdg" data="$BATS_TEST_TMPDIR/data"
  local repo="$BATS_TEST_TMPDIR/repo" lane="$BATS_TEST_TMPDIR/lane" stub="$BATS_TEST_TMPDIR/home/.local/bin"
  local skills="$BATS_TEST_TMPDIR/skills" exts="$BATS_TEST_TMPDIR/pi-extensions"
  local argv="$BATS_TEST_TMPDIR/nono.argv" calls="$BATS_TEST_TMPDIR/nono.calls" eng="$BATS_TEST_TMPDIR/engram.calls"
  local harness="$BATS_TEST_TMPDIR/harness.argv" want before cmd_name cmd_path
  mkdir -p "$cfg/dcg" "$cfg/claude" "$cfg/pi/agent/roles" "$cfg/agents" "$home" "$repo" "$stub" \
    "$data/agents/roles/reviewer" "$skills/ce-work" "$skills/ce-debug" \
    "$exts/gentle-engram" "$exts/pi-lens/dist"

  # Everything the launcher inspects before a role launch: the DCG guards (their
  # files must exist and Claude's self-test must pass), the config root, and the
  # rendered role table with its absolute paths, exactly as roles.json.tmpl
  # writes them.
  printf '// core\n' >"$cfg/dcg/guard-core.mjs"
  printf '// pi\n' >"$cfg/dcg/pi-guard.ts"
  printf '// guard\n' >"$cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$cfg/dcg/claude-settings.json"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs"}]}]}}\n' >"$cfg/claude/settings.json"
  # Cursor's guardrail pair: the guard the hook runs, and the hook file that puts
  # it in front of Cursor's shell commands.
  mkdir -p "$cfg/cursor-agent"
  printf '// cursor guard\n' >"$cfg/dcg/cursor-guard.mjs"
  printf '%s\n' '{"version":1,"hooks":{"beforeShellExecution":[{"command":"sh -c n=$(command -v node) $XDG_CONFIG_HOME/dcg/cursor-guard.mjs"}]}}' >"$cfg/cursor-agent/hooks.json"
  printf 'worker role prompt\n' >"$cfg/pi/agent/roles/worker.md"
  printf 'reviewer role prompt\n' >"$cfg/pi/agent/roles/reviewer.md"
  printf 'orchestrator role prompt\n' >"$cfg/pi/agent/roles/orchestrator.md"
  printf '{"skillOverrides":{}}\n' >"$data/agents/roles/reviewer/settings.json"
  cat >"$cfg/agents/roles.json" <<JSON
{
  "roles": {
    "orchestrator": {"claude_plugins": [], "extensions": [], "model": "big:medium", "prompt": "$cfg/pi/agent/roles/orchestrator.md", "provider": "anthropic", "sandbox": "orchestrator", "skills": [], "tools": ["read", "bash"]},
    "reviewer": {"claude_plugins": ["engram"], "extensions": [], "model": "frontier:high", "prompt": "$cfg/pi/agent/roles/reviewer.md", "provider": "openrouter", "sandbox": "readonly", "skills": [], "tools": ["read", "grep"]},
    "worker": {"claude_plugins": ["engram"], "extensions": ["$exts/gentle-engram/index.ts", "$exts/pi-lens/dist/index.js"], "model": "medium:high", "prompt": "$cfg/pi/agent/roles/worker.md", "provider": "local", "sandbox": "worker", "skills": ["$skills/ce-work", "$skills/ce-debug"], "tools": ["read", "edit", "write", "bash"]}
  }
}
JSON

  # Stub binaries: nono records its argv one per line and never sandboxes, the
  # harness stubs would print their argv if anything reached them, engram/curl
  # satisfy the supervision probe without a real daemon, and pkill/pgrep never
  # signal one. The stub dir is $HOME/.local/bin, so the launcher's PATH
  # bootstrap is what finds nono when PATH is launchd's.
  cat >"$stub/nono" <<'STUB'
#!/bin/sh
: >"$NONO_ARGV"
for a in "$@"; do printf '%s\n' "$a" >>"$NONO_ARGV"; done
printf 'x\n' >>"$NONO_CALLS"
STUB
  for a in pi claude cursor-agent; do
    printf '#!/bin/sh\nprintf "%s argv %%s\\n" "$*"\n' "$a" >"$stub/$a"
  done
  cat >"$stub/engram" <<'STUB'
#!/bin/sh
printf 'x\n' >>"$ENGRAM_CALLS"
printf 'engram-stub 0.0.0\n'
STUB
  printf '#!/bin/sh\nexit 0\n' >"$stub/curl"
  printf '#!/bin/sh\nexit 1\n' >"$stub/pgrep"
  printf '#!/bin/sh\nexit 0\n' >"$stub/pkill"
  chmod +x "$stub/nono" "$stub/pi" "$stub/claude" "$stub/cursor-agent" "$stub/engram" "$stub/curl" "$stub/pgrep" "$stub/pkill"
  for cmd_name in uname git jq node sh mkdir cat stat seq sed grep awk tr rm mktemp date readlink head tail sort find nohup env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done
  export NONO_ARGV="$argv" NONO_CALLS="$calls" ENGRAM_CALLS="$eng"

  # A throwaway repo plus one linked worktree: a role session refuses the
  # primary checkout, where the git dir is the common dir.
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  git -C "$repo" worktree add -q "$lane" -b wt/lane HEAD

  # The fixture host: the stub dir leads PATH, so no case can reach the host's
  # real nono, engram or harnesses, and launchd_path reaches that dir only
  # through the launcher's own bootstrap.
  launch() {
    env -u AGENT_SANDBOX HOME="$home" PATH="$stub:$PATH" XDG_CONFIG_HOME="$cfg" \
      XDG_DATA_HOME="$data" XDG_STATE_HOME="$home/.local/state" ENGRAM_PORT=59436 "$bin" "$@"
  }
  launchd_path() {
    env -u AGENT_SANDBOX HOME="$home" PATH=/usr/bin:/bin XDG_CONFIG_HOME="$cfg" \
      XDG_DATA_HOME="$data" XDG_STATE_HOME="$home/.local/state" ENGRAM_PORT=59436 "$bin" "$@"
  }
  # What the launcher hands the harness: nono's own read/allow grants follow the
  # `--`, so the harness argv starts at the harness word itself.
  harness_argv() {
    awk -v bin="$1" '/^--$/ { seen = 1 } seen && $0 == bin { go = 1 } go' "$argv" >"$harness"
  }
  argval() { awk -v want="$1" 'prev == want { print; exit } { prev = $0 }' "$2"; }
  runs() { grep -c '' "$1" 2>/dev/null || true; }

  # 1. pi worker: the worker tier, then the role's own argv in the listed order, with
  #    Paseo's appended --mode last and nothing on stdout before the harness.
  cd "$lane"
  run --separate-stderr launch pi --role worker --mode rpc
  [ "$status" -eq 0 ] || fail "pi worker role launch failed: $stderr"
  [ -z "$output" ] || fail "a role launch wrote to stdout before the harness: $output"
  [[ "$stderr" == *"Launch: nono run --profile pi-worker"* ]] || fail "pi worker did not head for the worker tier: $stderr"
  # The pack hint names the harness's own pack, never the tier profile this
  # launch loads: a worker told to pull `nolabs-ai/pi-worker` pulls nothing.
  [[ "$stderr" == *"nono pack nolabs-ai/pi is not installed"* ]] ||
    fail "the pack hint did not name the pi pack: $stderr"
  [[ "$stderr" != *"nolabs-ai/pi-worker"* ]] ||
    fail "the pack hint named the tier profile, not the harness: $stderr"
  [ "$(argval --profile "$argv")" = pi-worker ] || fail "pi worker selected the wrong tier: $(cat "$argv")"
  harness_argv pi
  want="$(printf '%s\n' pi -ne -ns -e builtin:mcp \
    --skill "$skills/ce-work" --skill "$skills/ce-debug" \
    --extension "$exts/gentle-engram/index.ts" --extension "$exts/pi-lens/dist/index.js" \
    --extension "$cfg/dcg/pi-guard.ts" --tools 'read,edit,write,bash' \
    --provider local --model medium:high --append-system-prompt 'worker role prompt' --mode rpc)"
  [ "$(cat "$harness")" = "$want" ] || fail "pi worker argv is wrong:
$(cat "$harness")"

  # 2. claude reviewer: the readonly tier, one --settings (the role folder's),
  #    and the role flags that scope its agents, tools and permission mode. No
  #    prompt flag at all: --agent carries the role body and the Paseo addendum.
  run --separate-stderr launch claude --role reviewer
  [ "$status" -eq 0 ] || fail "claude reviewer role launch failed: $stderr"
  [ "$(argval --profile "$argv")" = claude-readonly ] || fail "claude reviewer selected the wrong tier: $(cat "$argv")"
  [[ "$stderr" == *"nono pack nolabs-ai/claude is not installed"* ]] ||
    fail "the pack hint did not name the claude pack: $stderr"
  [[ "$stderr" != *"nolabs-ai/claude-readonly"* ]] ||
    fail "the pack hint named the tier profile, not the harness: $stderr"
  harness_argv claude
  want="$(printf '%s\n' claude --add-dir "$data/agents/roles/reviewer" --agent reviewer \
    --settings "$data/agents/roles/reviewer/settings.json" --disallowedTools Agent \
    --permission-mode bypassPermissions)"
  [ "$(cat "$harness")" = "$want" ] || fail "claude reviewer argv is wrong:
$(cat "$harness")"
  [ "$(grep -c -Fx -- --settings "$harness")" = 1 ] || fail "claude reviewer holds more than one --settings: $(cat "$harness")"
  ! grep -q -- '--append-system-prompt' "$harness" ||
    fail "claude role launch appended a prompt the agent file already carries: $(cat "$harness")"

  # 2b. cursor orchestrator: the only tier Cursor renders, with the
  #     workspace-trust flag and nothing else — the role prompt arrives through
  #     the Paseo agent profile, and its skills stay at the default list.
  run --separate-stderr launch cursor --role orchestrator acp
  [ "$status" -eq 0 ] || fail "cursor orchestrator role launch failed: $stderr"
  [ -z "$output" ] || fail "a cursor role launch wrote to stdout before the harness: $output"
  [ "$(argval --profile "$argv")" = cursor-orchestrator ] || fail "cursor orchestrator selected the wrong tier: $(cat "$argv")"
  harness_argv cursor-agent
  [ "$(cat "$harness")" = "$(printf '%s\n' cursor-agent --trust acp)" ] || fail "cursor orchestrator argv is wrong:
$(cat "$harness")"
  # Cursor's profile extends nono's built-in `default`, so no pack hint may name
  # a pack that does not exist.
  [[ "$stderr" != *"nono pack"* ]] || fail "cursor got a hint for a pack it has no: $stderr"

  # A host whose cursor guard is gone refuses before nono: with no guard file the
  # hook cannot answer, so every shell command Cursor runs would be unguarded.
  mv "$cfg/dcg/cursor-guard.mjs" "$cfg/dcg/cursor-guard.mjs.hold"
  before="$(runs "$calls")"
  run --separate-stderr launch cursor --role orchestrator acp
  mv "$cfg/dcg/cursor-guard.mjs.hold" "$cfg/dcg/cursor-guard.mjs"
  [ "$status" -ne 0 ] || fail "cursor started with no cursor-guard.mjs: $output"
  [[ "$stderr" == *"Guardrail missing"* && "$stderr" == *"cursor-guard.mjs"* ]] ||
    fail "expected a missing-guard refusal naming the cursor guard: $stderr"
  [ "$(runs "$calls")" = "$before" ] || fail "a cursor launch refused for its guard still exec'd nono"

  # A non-orchestrator tier is not rendered for cursor, so a role launch dies
  # before nono instead of starting a sandbox the profile cannot name.
  before="$(runs "$calls")"
  run --separate-stderr launch cursor --role worker
  [ "$status" -ne 0 ] || fail "--role worker was accepted for cursor: $output"
  [[ "$stderr" == *"has no cursor tier"* ]] || fail "expected a cursor tier refusal: $stderr"
  [ "$(runs "$calls")" = "$before" ] || fail "a refused cursor role launch still exec'd nono"

  # 3. a default claude launch keeps the DCG settings file and takes no
  #    permission mode (only a role session bypasses prompts).
  run --separate-stderr launch claude
  [ "$status" -eq 0 ] || fail "default claude launch failed: $stderr"
  harness_argv claude
  [ "$(argval --settings "$harness")" = "$cfg/dcg/claude-settings.json" ] ||
    fail "the default claude launch lost its DCG settings: $(cat "$harness")"
  [ "$(grep -c -Fx -- --settings "$harness")" = 1 ] || fail "the default claude launch holds more than one --settings: $(cat "$harness")"
  ! grep -qF -- --permission-mode "$harness" || fail "a default claude launch must take no permission mode: $(cat "$harness")"
  [ -z "$(grep -F -- --agent "$harness" || true)" ] || fail "a default claude launch must name no role agent: $(cat "$harness")"

  # 4. every unsandboxed role path refuses before any exec, on stderr.
  cd "$repo"
  before="$(runs "$calls")"
  run --separate-stderr launch pi --role worker --no-sandbox
  [ "$status" -ne 0 ] || fail "--role accepted --no-sandbox: $output"
  [ -z "$output" ] || fail "a refusal wrote to stdout: $output"
  [[ "$stderr" == *"--role refuses --no-sandbox"* ]] || fail "expected a --no-sandbox refusal: $stderr"

  run --separate-stderr launch pi --role worker -w
  [ "$status" -ne 0 ] || fail "--role accepted -w: $output"
  [[ "$stderr" == *"--role refuses -w"* ]] || fail "expected a -w refusal: $stderr"

  run --separate-stderr launch pi --role worker
  [ "$status" -ne 0 ] || fail "--role accepted the primary checkout: $output"
  [[ "$stderr" == *"--role refuses the primary checkout"* ]] || fail "expected a primary-checkout refusal: $stderr"

  # A host with no nono anywhere: a bare $HOME holds no ~/.local/bin, so the
  # PATH bootstrap has nothing to find.
  local bare_home="$BATS_TEST_TMPDIR/no-nono-home"
  mkdir -p "$bare_home"
  run --separate-stderr env -u AGENT_SANDBOX HOME="$bare_home" PATH=/usr/bin:/bin \
    XDG_CONFIG_HOME="$cfg" XDG_DATA_HOME="$data" "$bin" pi --role worker
  [ "$status" -ne 0 ] || fail "--role accepted a nono-absent host: $output"
  [[ "$stderr" == *"--role needs nono"* ]] || fail "expected a nono refusal: $stderr"

  run --separate-stderr launch pi --role nope
  [ "$status" -ne 0 ] || fail "an unknown role was accepted: $output"
  [[ "$stderr" == *'unknown role "nope"'* ]] || fail "expected an unknown-role refusal: $stderr"
  [[ "$stderr" == *"known roles are orchestrator, reviewer, worker"* ]] || fail "the unknown-role refusal must name the known roles: $stderr"
  [ "$(runs "$calls")" = "$before" ] || fail "a refused role launch still exec'd nono"

  # 5. exec: a plain command in a tier, with no agent's supervision, guards or
  #    harness argv around it.
  before="$(runs "$eng")"
  run --separate-stderr launch exec --tier worker -- sh -c true
  [ "$status" -eq 0 ] || fail "agent exec --tier worker failed: $stderr"
  [ -z "$output" ] || fail "agent exec wrote to stdout: $output"
  [ "$(argval --profile "$argv")" = pi-worker ] || fail "agent exec did not use the worker tier: $(cat "$argv")"
  grep -Fxq true "$argv" || fail "agent exec did not hand the command to nono: $(cat "$argv")"
  ! grep -qF pi-guard.ts "$argv" || fail "agent exec loaded the DCG guard extension: $(cat "$argv")"
  ! grep -qiF engram "$argv" || fail "agent exec put an engram word in the argv: $(cat "$argv")"
  [ "$(runs "$eng")" = "$before" ] || fail "agent exec supervised engram"

  run --separate-stderr launch exec -- sh -c true
  [ "$status" -ne 0 ] || fail "agent exec accepted a missing --tier: $output"
  [[ "$stderr" == *"--tier"* ]] || fail "expected a --tier refusal: $stderr"
  run --separate-stderr launch exec --tier bogus -- sh -c true
  [ "$status" -ne 0 ] || fail "agent exec accepted an unknown tier: $output"
  [[ "$stderr" == *"unknown tier"* ]] || fail "expected an unknown-tier refusal: $stderr"

  # 6. launchd's PATH: the bootstrap adds ~/.local/bin, so the role
  #    path finds nono and jq from the stub dir alone, and the exec path runs the
  #    stub nono itself. A whole role launch cannot run here: on that PATH the
  #    host's real curl shadows the stub and nothing answers the engram probe.
  cd "$lane"
  run --separate-stderr launchd_path pi --role nope
  [ "$status" -ne 0 ] || fail "a role launch on launchd's PATH found no nono: $stderr"
  [[ "$stderr" == *'unknown role "nope"'* ]] || fail "the bootstrap did not find nono and jq: $stderr"
  before="$(runs "$calls")"
  run --separate-stderr launchd_path exec --tier readonly -- sh -c true
  [ "$status" -eq 0 ] || fail "agent exec on launchd's PATH failed: $stderr"
  [ "$(argval --profile "$argv")" = pi-readonly ] || fail "the bootstrap did not reach nono: $stderr"
  [ "$(runs "$calls")" = "$((before + 1))" ] || fail "the bootstrap found no nono to exec"

  # 7. Manifest check: a default or orchestrator launch checks the managed files,
  #    a mismatch refuses and names the file, and a worker never reads it.
  local manifest="$data/agents/managed.sha256" target="$cfg/agents/roles.json"
  if command -v sha256sum >/dev/null 2>&1; then
    digest() { sha256sum "$1" | awk '{ print $1 }'; }
  else
    digest() { shasum -a 256 "$1" | awk '{ print $1 }'; }
  fi
  printf '%s  %s\n' "$(digest "$target")" "$target" >"$manifest"
  run --separate-stderr launch pi
  [ "$status" -eq 0 ] || fail "a default launch refused a matching manifest: $stderr"
  [ "$(argval --profile "$argv")" = pi ] || fail "a default launch selected the wrong profile: $(cat "$argv")"
  run --separate-stderr launch pi --role orchestrator --mode rpc
  [ "$status" -eq 0 ] || fail "an orchestrator launch refused a matching manifest: $stderr"
  [ "$(argval --profile "$argv")" = pi-orchestrator ] || fail "an orchestrator launch selected the wrong tier: $(cat "$argv")"

  printf '%064d  %s\n' 0 "$target" >"$manifest"
  run --separate-stderr launch pi
  [ "$status" -ne 0 ] || fail "a default launch ignored managed config drift: $output"
  [[ "$stderr" == *"Managed config drift"* && "$stderr" == *"$target"* ]] || fail "the drift refusal must name the file: $stderr"
  before="$(runs "$calls")"
  run --separate-stderr launch pi --role worker --mode rpc
  [ "$status" -eq 0 ] || fail "a worker role launch read the managed manifest: $stderr"
  [ "$(argval --profile "$argv")" = pi-worker ] || fail "a worker role launch lost its tier: $(cat "$argv")"
  [ "$(runs "$calls")" = "$((before + 1))" ] || fail "a worker role launch did not exec nono"

  # 7b. The extensions tree is a closed set: one `# extensions-root` dir plus one
  #     `# extensions-file` per recorded file. A matching listing launches, an
  #     unlisted file and a listed file gone from disk each refuse and name the
  #     path, and an older hash-only manifest verifies nothing and says nothing.
  local ext_root="$exts" extra="$exts/planted.mjs"
  local ext_a="$exts/gentle-engram/index.ts" ext_b="$exts/pi-lens/dist/index.js"
  printf '// engram\n' >"$ext_a"
  printf '// lens\n' >"$ext_b"
  ext_manifest() {
    {
      printf '%s  %s\n' "$(digest "$target")" "$target"
      printf '# extensions-root %s\n# extensions-file %s\n# extensions-file %s\n' "$ext_root" "$ext_a" "$ext_b"
    } >"$manifest"
  }

  ext_manifest
  run --separate-stderr launch pi
  [ "$status" -eq 0 ] || fail "a launch refused a matching extensions listing: $stderr"

  printf '// planted\n' >"$extra"
  run --separate-stderr launch pi
  [ "$status" -ne 0 ] || fail "a launch accepted an extension the manifest never lists: $output"
  [[ "$stderr" == *"Managed config drift"* && "$stderr" == *"$extra"* ]] ||
    fail "the extra-extension refusal must name the file: $stderr"

  rm -f "$extra" "$ext_a"
  ext_manifest
  run --separate-stderr launch pi
  [ "$status" -ne 0 ] || fail "a launch accepted a listed extension gone from disk: $output"
  [[ "$stderr" == *"Managed config drift"* && "$stderr" == *"$ext_a"* ]] ||
    fail "the missing-extension refusal must name the file: $stderr"

  # An older manifest carries no listing: the tree is unchecked, so an extra file
  # neither refuses the launch nor earns a word about itself.
  printf '%s  %s\n' "$(digest "$target")" "$target" >"$manifest"
  printf '// planted\n' >"$extra"
  run --separate-stderr launch pi
  [ "$status" -eq 0 ] || fail "an older hash-only manifest refused an extra extension file: $stderr"
  [[ "$stderr" != *"$extra"* ]] || fail "an older manifest must say nothing about the tree: $stderr"
}

# The Claude role session reads its role body and its Paseo duties from the agent
# file inside its role folder, so a Claude-plus-Paseo host that never rendered that
# folder has neither: the launch must refuse and name the folder, not start a
# session with no role text at all.
@test "agent launcher refuses a claude role launch whose role folder is absent" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local home="$BATS_TEST_TMPDIR/home" cfg="$BATS_TEST_TMPDIR/xdg" data="$BATS_TEST_TMPDIR/data"
  local repo="$BATS_TEST_TMPDIR/repo" lane="$BATS_TEST_TMPDIR/lane" stub="$BATS_TEST_TMPDIR/home/.local/bin"
  local argv="$BATS_TEST_TMPDIR/nono.argv" calls="$BATS_TEST_TMPDIR/nono.calls"
  local role_dir="$data/agents/roles/reviewer" cmd_name cmd_path
  mkdir -p "$cfg/dcg" "$cfg/claude" "$cfg/pi/agent/roles" "$cfg/agents" "$home" "$repo" "$stub"

  # The role-launch fixture minus the role folder: guards and role table present,
  # $role_dir never rendered, so no agent file and no role settings.
  printf '// core\n' >"$cfg/dcg/guard-core.mjs"
  printf '// guard\n' >"$cfg/dcg/claude-guard.mjs"
  printf '{}\n' >"$cfg/dcg/claude-settings.json"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"command":"node ~/.config/dcg/claude-guard.mjs"}]}]}}\n' >"$cfg/claude/settings.json"
  cat >"$cfg/agents/roles.json" <<JSON
{
  "roles": {
    "reviewer": {"claude_plugins": [], "extensions": [], "model": "frontier:high", "prompt": "$cfg/pi/agent/roles/reviewer.md", "provider": "openrouter", "sandbox": "readonly", "skills": [], "tools": ["read", "grep"]}
  }
}
JSON

  cat >"$stub/nono" <<STUB
#!/bin/sh
: >"$argv"
for a in "\$@"; do printf '%s\n' "\$a" >>"$argv"; done
printf 'x\n' >>"$calls"
STUB
  for cmd_name in claude engram curl pgrep pkill; do
    printf '#!/bin/sh
exit 0
' >"$stub/$cmd_name"
  done
  chmod +x "$stub"/*
  for cmd_name in uname git jq node sh mkdir cat stat seq sed grep awk tr rm mktemp date readlink head tail sort find nohup env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done

  # A role session runs in a linked worktree, never the primary checkout.
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  git -C "$repo" worktree add -q "$lane" -b wt/lane HEAD
  cd "$lane"

  run --separate-stderr env -u AGENT_SANDBOX HOME="$home" PATH="$stub:$PATH" XDG_CONFIG_HOME="$cfg" \
    XDG_DATA_HOME="$data" XDG_STATE_HOME="$home/.local/state" ENGRAM_PORT=59436 \
    "$bin" claude --role reviewer
  [ "$status" -ne 0 ] || fail "a claude role launch accepted an absent role folder: $output"
  [ -z "$output" ] || fail "a refusal wrote to stdout: $output"
  [[ "$stderr" == *"--role reviewer needs its role folder"* && "$stderr" == *"$role_dir"* ]] ||
    fail "the refusal must name the missing role folder: $stderr"
  [ ! -e "$calls" ] || fail "a refused claude role launch still exec'd nono"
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
    for exec_path in "$HOME/.local/share/zsh/history" "$HOME/.local/share/bash/history" "$HOME/.bash_history"; do
      r_status="$(XDG_RUNTIME_DIR="$runtime_dir" nono why --profile "$agent" --path "$exec_path" --op read --json 2>/dev/null | jq -r '.status')"
      [ "$r_status" = "denied" ] || fail "nono why ($agent read $exec_path) = $r_status (want denied)"
    done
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

# Role-tier live probes. The git cases — a worker commit in a linked
# worktree, refusal to write the repo's .git/hooks and .git/config, refusal to
# replace a worktree's .git file, and the orchestrator's merge and push — live
# with the launcher, which owns that narrow git grant; a static tier profile
# cannot express them (see the "Role tiers" comment in sandbox.toml).

@test "nono readonly tier holds its cwd read-only and no non-orchestrator tier reaches the daemon port" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -d "$HOME/.config/nono/packages/nolabs-ai/pi" ] || skip "pi pack not pulled"
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: live nono probe is host-authoritative"
  local runtime_dir="$BATS_TEST_TMPDIR/runtime" probe="$BATS_TEST_TMPDIR/probe" tout
  local tier
  for tier in worker readonly orchestrator; do
    [ -f "$HOME/.config/nono/profiles/pi-$tier.json" ] || skip "pi-$tier profile not applied"
  done
  tout="$(command -v gtimeout || command -v timeout || true)"
  [ -n "$tout" ] || skip "no timeout binary"
  mkdir -p "$runtime_dir" "$probe"
  # A closed TCP port reports ECONNREFUSED, the sandbox's refusal EPERM, so the
  # probe needs no listener and cannot be confused by a daemon that is running.
  cat >"$probe/port.js" <<'JS'
    const sock = require("net").connect(Number(process.argv[2]), "127.0.0.1");
    sock.on("connect", () => { console.log("port-reached"); sock.destroy(); });
    sock.on("error", (e) => console.log(e.code === "EPERM" || e.code === "EACCES" ? "port-denied" : "port-reached"));
JS

  # `--allow-cwd` grants the cwd at the profile's level, so a refused write here
  # is the readonly level and not a missing grant.
  run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run --profile pi-readonly --allow-cwd -- sh -c "printf y > created.txt"' \
    _ "$probe" "$tout" "$runtime_dir"
  [ "$status" -ne 0 ] || fail "the readonly tier wrote its cwd: $output"
  [ ! -e "$probe/created.txt" ] || fail "the readonly tier created a file in its cwd"

  # The daemon port is the orchestrator's alone.
  run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run --profile pi-worker --allow-cwd -- node port.js 6767' \
    _ "$probe" "$tout" "$runtime_dir"
  [[ "$output" == *"port-denied"* ]] || fail "the worker tier reached the daemon port: $output"
  run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run --profile pi-readonly --allow-cwd -- node port.js 6767' \
    _ "$probe" "$tout" "$runtime_dir"
  [[ "$output" == *"port-denied"* ]] || fail "the readonly tier reached the daemon port: $output"
  run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run --profile pi-orchestrator --allow-cwd -- node port.js 6767' \
    _ "$probe" "$tout" "$runtime_dir"
  [[ "$output" == *"port-reached"* ]] || fail "the orchestrator tier cannot reach the daemon port: $output"
  # Engram's port is a base grant, so every tier keeps it.
  run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run --profile pi-readonly --allow-cwd -- node port.js 7437' \
    _ "$probe" "$tout" "$runtime_dir"
  [[ "$output" == *"port-reached"* ]] || fail "the readonly tier lost engram's port: $output"
}

@test "pi lean-footer reports state, cache, live child throughput and fit-to-width, stamps preset routes and guards /preset names" {
  require_cmd node
  require_cmd git
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-footer/index.ts"
  local agent="$BATS_TEST_TMPDIR/agent" bare="$BATS_TEST_TMPDIR/bare" repo="$BATS_TEST_TMPDIR/repo"
  assert_file_exists "$src"

  # Scratch agent dir shaped like the applied one: the extension finds its
  # presets.json and the pi-subagents limit from its own module path. The bare
  # copy has no presets.json, which must never stop pi from loading it.
  mkdir -p "$agent/extensions/lean-footer" "$agent/extensions/subagent" "$bare/extensions/lean-footer"
  cp "$src" "$agent/extensions/lean-footer/index.ts"
  cp "$src" "$bare/extensions/lean-footer/index.ts"
  printf '%s\n' '{"maxActiveAsyncRunsPerSession":5}' >"$agent/extensions/subagent/config.json"
  cat >"$agent/presets.json" <<'EOF'
{
  "balanced": {
    "orchestrator": "provA/big-model:high",
    "explorer": "provA/small-model:off",
    "researcher": "provA/small-model:off",
    "worker": "provA/worker-model:medium",
    "reviewer": "provA/reviewer-model:xhigh"
  },
  "deepseek": {
    "orchestrator": "provA/big-model:high",
    "explorer": "provC/small-model:off",
    "researcher": "provC/small-model:off",
    "worker": "provC/worker-model:medium",
    "reviewer": "provC/reviewer-model:xhigh"
  },
  "qwen": {
    "orchestrator": "provB/big-model:xhigh",
    "explorer": "provB/small-model:low",
    "researcher": "provB/small-model:low",
    "worker": "provB/worker-model:high",
    "reviewer": "provB/reviewer-model:xhigh"
  }
}
EOF
  local qwen_worker qwen_explorer balanced_worker deepseek_worker
  qwen_worker="$(jq -r '.qwen.worker' "$agent/presets.json")"
  qwen_explorer="$(jq -r '.qwen.explorer' "$agent/presets.json")"
  balanced_worker="$(jq -r '.balanced.worker' "$agent/presets.json")"
  deepseek_worker="$(jq -r '.deepseek.worker' "$agent/presets.json")"

  # The footer measures cells with pi's own visibleWidth, which pi hands to every
  # extension as a virtual module (pi 1.7.0 extensions/virtual-modules.js). Plain
  # node has no such alias, so the scratch tree carries a stub at the node_modules
  # both scratch copies resolve against. The ranges are the ones a footer can meet:
  # CJK, Hangul, half-width katakana and the full-width forms.
  local stub="$BATS_TEST_TMPDIR/node_modules/@earendil-works/pi-tui"
  mkdir -p "$stub"
  printf '%s\n' '{"name":"@earendil-works/pi-tui","version":"0.0.0","type":"module","main":"index.js"}' >"$stub/package.json"
  cat >"$stub/index.js" <<'EOF'
// Test stub for pi's virtual @earendil-works/pi-tui module: cell widths, nothing else.
const ansi = /\u001b\[[0-9;]*m/g;
const wide = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]/;
export function visibleWidth(text) {
  let cells = 0;
  for (const char of String(text).replace(ansi, "")) cells += wide.test(char) ? 2 : 1;
  return cells;
}
export function stripTerminalSequences(text) {
  return String(text).replace(ansi, "");
}
EOF

  # A real scratch repo, no network: one changed path, one untracked path, and one
  # commit the upstream has not seen, which is what the footer's single git call
  # reports.
  mkdir -p "$repo"
  git -C "$repo" init -q
  printf 'one\n' >"$repo/file"
  git -C "$repo" add file
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qm one
  git -C "$repo" init -q --bare "$BATS_TEST_TMPDIR/remote.git"
  git -C "$repo" remote add origin "$BATS_TEST_TMPDIR/remote.git"
  git -C "$repo" push -q -u origin HEAD:refs/heads/main
  printf 'two\n' >>"$repo/file"
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -qam two
  printf 'dirty\n' >>"$repo/file"
  printf 'new\n' >"$repo/untracked"

  # pi-subagents' async run tree, reached through the TMPDIR the harness pins below.
  # The run that gets no directory at all is the footer's silent-degrade case.
  mkdir -p "$BATS_TEST_TMPDIR/tmp/pi-subagents-uid-0/async-subagent-runs/r-live"

  run node --input-type=module -e '
    // The footer shortens the cwd against HOME, so pin HOME to the scratch root:
    // the cwd field then reads the same "~/repo" on every host.
    process.env.HOME = "'"$BATS_TEST_TMPDIR"'";
    // Pin the sandbox marker the launcher exports, so the exception-only ⚠ is
    // exercised both ways instead of depending on who ran the suite.
    process.env.AGENT_SANDBOX = "1";
    // Pin the pi-subagents async root to the scratch tree as well: the footer
    // resolves TMPDIR/pi-subagents-uid-*/async-subagent-runs/<runId> for a live run.
    process.env.TMPDIR = "'"$BATS_TEST_TMPDIR"'/tmp";
    const { mkdirSync, renameSync, writeFileSync } = await import("node:fs");
    const { default: leanFooter } = await import("'"$agent"'/extensions/lean-footer/index.ts");
    const bad = (why) => { console.error(why); process.exit(1); };
    const stub = (impl = leanFooter) => {
      const events = new Map();
      const bus = new Map();
      const commands = {};
      const api = {
        changes: [],
        entries: [],
        on: (name, fn) => events.set(name, fn),
        events: { on: (name, fn) => bus.set(name, fn) },
        registerCommand: (name, opts) => { commands[name] = opts; },
        setModel: async (model) => { api.changes.push(`model:${model.provider}/${model.id}`); return true; },
        setThinkingLevel: (level) => { api.changes.push(`thinking:${level}`); },
        appendEntry: (type, data) => { api.entries.push({ type, data }); },
        getThinkingLevel: () => "xhigh",
      };
      impl(api);
      return { api, bus, commands, events };
    };
    const notices = [];
    let footerFactory = null;
    const usage = { tokens: 20000, contextWindow: 200000, percent: 10 };
    // A ledger whose cache ratio rounds without drift: 2200 cache reads of 3810 read.
    const ledger = [
      { type: "message", message: { role: "assistant", usage: { input: 1200, output: 340, cacheRead: 1200, cacheWrite: 410, cost: { total: 0.42 } } } },
      { type: "usage", usage: { input: 0, output: 0, cacheRead: 1000, cacheWrite: 0, cost: { total: 0 } } },
    ];
    const ctx = {
      hasUI: true,
      model: { provider: "provB", id: "big-model" },
      thinkingLevel: "xhigh",
      modelRegistry: { find: (provider, id) => ({ provider, id }) },
      sessionManager: {
        getEntries: () => ledger,
        getCwd: () => "'"$repo"'",
        // pi-subagents tags runs with the session FILE when one exists, so the
        // stub must expose both — otherwise the filter bug this pins is invisible.
        getSessionFile: () => "'"$repo"'/sess-1.jsonl",
        getSessionId: () => "s-1",
      },
      getContextUsage: () => usage,
      ui: { notify: (msg) => notices.push(msg), setFooter: (factory) => { footerFactory = factory; } },
    };

    const { api, bus, commands, events } = stub();
    if (!commands.preset) bad("no /preset command registered");
    await events.get("session_start")({}, ctx);

    // Row 1: preset, model, thinking | context used/window (%), activity, subagents.
    // Row 2: cwd, branch and its deltas | cache %, tok/s, cost, statuses, sandbox ⚠.
    if (typeof footerFactory !== "function") bad("session_start installed no footer");
    let renders = 0;
    let branchChange;
    const colors = [];
    // The stub records the theme token each run was drawn with: the colour bands
    // are behaviour, and a stub that dropped the role would hide their regressions.
    // `coloured` later switches the same stub to real escapes, so the width maths
    // can be re-checked against the very same state rather than a second footer.
    let coloured = false;
    const footer = footerFactory(
      { requestRender: () => { renders += 1; } },
      { fg: (role, text) => { colors.push([role, text]); return coloured ? `\u001b[38;2;205;214;244m${text}\u001b[39m` : text; } },
      {
        getGitBranch: () => "main",
        getExtensionStatuses: () => new Map([["other", "\u001b[32mother\u001b[0m status"]]),
        onBranchChange: (cb) => { branchChange = cb; return () => {}; },
      },
    );
    if (typeof footer.invalidate !== "function" || typeof footer.dispose !== "function") bad("footer contract broken");
    const draw = () => footer.render(120).join(" ");
    const roleOf = (needle) => colors.filter(([, text]) => text.startsWith(needle)).at(-1)?.[0];
    // Dirty and ahead/behind arrive from one debounced git call, so wait for that
    // call rather than guessing a duration: $repo has one changed path, one
    // untracked path, and one commit its upstream has not seen.
    for (let waited = 0; waited < 4000 && !draw().includes("✎"); waited += 100) {
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    const shown = ["qwen", "big-model", "xhigh", "ctx 20k/200k (10%)", "idle", "sub 0/5", "⎇ main ✎1 ✚1 · ⇡1", "cache 58%", "$0.42", "other status", "repo"];
    for (const want of shown) {
      if (!draw().includes(want)) bad(`footer lacks ${want}: ${draw()}`);
    }
    // The colour an extension ships with must not survive into the row: it is the
    // wrong colour here and it lies about how many columns the text costs.
    if (draw().includes("\u001b[")) bad(`a status kept its colour: ${JSON.stringify(draw())}`);
    branchChange();
    if (renders === 0) bad("branch change did not request a re-render");

    // Only the context band escalates, and only at these two steps: green below
    // the warning band, yellow at it, red at the error band.
    for (const [percent, want] of [[10, "success"], [69.9, "success"], [70, "warning"], [85, "error"]]) {
      usage.percent = percent;
      footer.render(120);
      if (roleOf("20k/200k") !== want) bad(`context band at ${percent}%: ${roleOf("20k/200k")}`);
      if (roleOf("(70%)") !== "warning" && percent === 70) bad("the percentage is not in the band colour");
    }
    usage.percent = 10;

    // Cache hit rate is cacheRead / (input + cacheRead + cacheWrite) over the
    // ledger, the same denominator the pi footer uses. It steps dim → text →
    // warning and stops there, because a low rate is a cost story, and steps up to
    // a coloured ↻ once the cache is doing the work.
    const read = ledger[0].message.usage.input;
    for (const [served, want, role] of [[0, "↻ 84%", "success"], [990, "61%", "dim"], [2490, "43%", "text"], [11990, "15%", "warning"], [41990, "5%", "warning"]]) {
      // Totals refresh on the events that append usage, never inside render().
      ledger[0].message.usage.input = served;
      await events.get("turn_end")({}, ctx);
      footer.render(120);
      if (roleOf(want) !== role) bad(`cache rate ${want} drawn as ${roleOf(want)}: ${draw()}`);
    }
    ledger[0].message.usage.input = read;
    await events.get("turn_end")({}, ctx);

    // Activity comes from pi lifecycle events: idle, thinking, the running
    // tool by name, and the blocked-on-UI signal, which outranks the tool.
    const step = async (event, payload = {}) => {
      const before = renders;
      await events.get(event)(payload, ctx);
      if (renders === before) bad(`${event} did not request a footer re-render`);
      return draw();
    };
    if (!(await step("agent_start")).includes("↻ thinking")) bad(`agent_start is not thinking: ${draw()}`);
    if (!(await step("tool_execution_start", { toolCallId: "c1", toolName: "read" })).includes("⚙ read")) {
      bad(`tool start lost the tool name: ${draw()}`);
    }
    if (!(await step("ui_prompt_start", { kind: "select" })).includes("⏸ waiting")) bad(`blocked on UI not shown: ${draw()}`);
    await step("ui_prompt_end", { kind: "select" });
    if (!(await step("tool_execution_end", { toolCallId: "c1", toolName: "read" })).includes("↻ thinking")) {
      bad(`tool end did not return to thinking: ${draw()}`);
    }
    if (!(await step("agent_end", { messages: [] })).includes("idle")) bad(`agent_end is not idle: ${draw()}`);

    // Two groups per row: left group at column 0, right group ending on the last
    // column, spaces the only separator. Exact strings, so the gap arithmetic and
    // the right-edge alignment are both checked.
    const head = "qwen · big-model · xhigh";
    const tail = "ctx 20k/200k (10%) · idle · sub 0/5";
    const place = "~/repo · ⎇ main ✎1 ✚1 · ⇡1";
    const spend = "cache 58% · $0.42 · other status";
    const at = (width, left, right) => `${left}${" ".repeat(Math.max(0, width - left.length - right.length))}${right}`;
    const check = (where, got, want) => {
      if (got !== want) bad(`${where} is not exact: got ${JSON.stringify(got)} (${got.length}), want ${JSON.stringify(want)} (${want.length})`);
    };
    check("row 1 at 120", footer.render(120)[0], at(120, head, tail));
    check("row 2 at 120", footer.render(120)[1], at(120, place, spend));
    check("row 1 at 80", footer.render(80)[0], at(80, head, tail));
    check("row 2 at 80", footer.render(80)[1], at(80, place, spend));
    // 60 columns: row 1 drops its cheapest fact, the subagent count, and row 2 still
    // fits all of it. Neither left group is touched.
    const shortTail = "ctx 20k/200k (10%) · idle";
    check("row 1 at 60", footer.render(60)[0], at(60, head, shortTail));
    check("row 2 at 60", footer.render(60)[1], at(60, place, spend));
    // 40 columns: no gap fits on row 1, so it reverts to a single fitted group in
    // priority order, which keeps the context band over the thinking level. On row 2
    // the cache rate drops first and only cost survives beside the path group.
    check("row 1 at 40", footer.render(40)[0], "qwen · big-model · ctx 20k/200k (10%)");
    check("row 2 at 40", footer.render(40)[1], at(40, place, "$0.42"));

    // Generation speed comes from real timing: pi stamps each assistant message with
    // the millisecond its request started, so the sample runs to message_end. Here
    // that is 1000 output tokens over a 10s request.
    const rateRenders = renders;
    await events.get("message_end")({ message: { role: "assistant", stopReason: "stop", timestamp: Date.now() - 10_000, usage: { output: 1000 } } }, ctx);
    if (renders === rateRenders) bad("message_end did not request a footer re-render");
    const rate = Number(/(\d+) t\/s/.exec(draw())?.[1] ?? 0);
    if (!(rate >= 99 && rate <= 101)) bad(`rolling throughput is not the sampled rate: ${draw()}`);
    // A sub-quarter-second sample is scheduling noise and an aborted request says
    // nothing about speed, so neither may enter the window and move the number.
    await events.get("message_end")({ message: { role: "assistant", stopReason: "stop", timestamp: Date.now() - 50, usage: { output: 400 } } }, ctx);
    await events.get("message_end")({ message: { role: "assistant", stopReason: "aborted", timestamp: Date.now() - 60_000, usage: { output: 10 } } }, ctx);
    if (Number(/(\d+) t\/s/.exec(draw())?.[1] ?? 0) !== rate) bad(`a noise or aborted sample moved the rate: ${draw()}`);

    // Exception-only safety mark: a launcher-marked sandbox draws nothing at all,
    // and the same footer without the marker ends on ⚠ — which is also the last
    // segment to be dropped as the terminal narrows, outlasting cost itself.
    if (draw().includes("⚠")) bad(`sandboxed session drew the ⚠: ${draw()}`);
    delete process.env.AGENT_SANDBOX;
    const warned = footer.render(120)[1];
    if (!warned.endsWith("⚠") || warned.length !== 120) bad(`unsandboxed row 2 does not end on ⚠ at column 120: ${JSON.stringify(warned)}`);
    if (roleOf("⚠") !== "warning") bad(`the ⚠ is not drawn as a warning: ${roleOf("⚠")}`);
    // Glyphs widened the path group, so the narrowest width where both cost and ⚠
    // compete is 34 columns: the path group fits, cost does not, and ⚠ keeps the
    // last column. Below that the row is omitted entirely rather than degraded.
    const lastStand = footer.render(34)[1] ?? "";
    if (!lastStand.endsWith("⚠") || lastStand.includes("$0.42")) bad(`the ⚠ did not outlast cost at 34 columns: ${JSON.stringify(lastStand)}`);
    process.env.AGENT_SANDBOX = "1";

    // Fit-to-width: whole segments only, never over the given width, and the row
    // count only ever falls as the terminal narrows, so row 2 goes before row 1
    // is degraded rather than both rows crumbling together.
    if (footer.render(120).length !== 2) bad("a wide footer did not draw both rows");
    let rows = 3;
    for (const width of [120, 80, 60, 40, 24, 12]) {
      const lines = footer.render(width);
      if (lines.length === 0) bad(`width ${width} rendered no rows`);
      if (lines.length > rows) bad(`width ${width} gained a row: ${JSON.stringify(lines)}`);
      rows = lines.length;
      for (const line of lines) {
        if (line.length > width) bad(`width ${width} overflowed by ${line.length - width}: ${line}`);
      }
    }
    // At 22 only the context fact is left on one row; below that nothing is
    // legible and the row degrades to a single ellipsis rather than to halves.
    const narrow = footer.render(22);
    if (narrow.length !== 1) bad(`width 22 kept row 2: ${JSON.stringify(narrow)}`);
    if (!narrow[0].includes("ctx")) bad(`width 22 dropped the context band: ${narrow[0]}`);

    // Running subagents come from pi-subagents lifecycle events on the shared
    // pi bus: only this session, only payloads that carry a run id.
    const emit = (name, payload) => {
      const before = renders;
      bus.get(name)(payload);
      if (renders === before) bad(`${name} did not request a footer re-render`);
    };
    emit("subagent:async-started", { id: "r-1", sessionId: "'"$repo"'/sess-1.jsonl" });
    emit("subagent:async-started", { id: "r-2" });
    // Ignored, so no re-render either: a run from another session, then a payload with no id.
    bus.get("subagent:async-started")({ id: "r-3", sessionId: "other-session" });
    bus.get("subagent:async-started")({ sessionId: "'"$repo"'/sess-1.jsonl" });
    if (!draw().includes("⏵ sub 2/5")) bad(`other session or id-less payload was counted: ${draw()}`);
    emit("subagent:async-complete", { id: "r-1" });
    if (!draw().includes("⏵ sub 1/5")) bad(`complete did not drop the run: ${draw()}`);
    emit("subagent:process-terminal", { runId: "r-2" });
    if (!draw().includes("sub 0/5")) bad(`process-terminal did not drop the run: ${draw()}`);
    if (draw().includes("⏵")) bad(`the ⏵ outlived the runs it marks: ${draw()}`);

    // Live child throughput comes from the status.json of a run, which pi-subagents
    // rewrites atomically — a rename over the file, which detaches a file-level
    // watcher after one update on darwin — so the fixture is renamed in the same way.
    const liveDir = `${process.env.TMPDIR}/pi-subagents-uid-0/async-subagent-runs/r-live`;
    const writeStatus = (state, spent) => {
      // A child reports the three counts pi-subagents writes for a step: what it
      // has generated and everything it has touched to generate it.
      const steps = spent.map(({ output, total }) => ({ status: state, startedAt: Date.now() - 1_000_000, turnCount: 3, tokens: { input: total - output, output, total } }));
      writeFileSync(`${liveDir}/.status.json.tmp`, JSON.stringify({ runId: "r-live", state, steps }));
      renameSync(`${liveDir}/.status.json.tmp`, `${liveDir}/status.json`);
    };
    // The watcher is event-driven, so wait for it rather than guess a duration.
    const until = async (ready) => {
      for (let waited = 0; waited < 4000; waited += 50) {
        if (ready()) return true;
        await new Promise((resolve) => setTimeout(resolve, 50));
      }
      return false;
    };
    // Both runs count and neither shows a figure or a rate: one has no status file
    // yet and the other no run directory, and reading neither may throw.
    emit("subagent:async-started", { id: "r-live", sessionId: "'"$repo"'/sess-1.jsonl" });
    emit("subagent:async-started", { id: "r-gone" });
    const empty120 = footer.render(120)[0];
    check("row 1 with no status file", empty120, at(120, head, "ctx 20k/200k (10%) · idle · ⏵ sub 2/5"));
    // Two running children: the figure is the sum of what they have spent, and the
    // update 1.1s later spent 10k more tokens while generating only 5k of them —
    // a prefill burst. The rate is that output delta (~4500/s); the spend delta
    // would print ~9000/s for prose that was never written.
    writeStatus("running", [{ output: 40_000, total: 100_000 }, { output: 9_000, total: 21_000 }]);
    if (!(await until(() => footer.render(120)[0].includes("121k")))) bad(`running children not summed: ${footer.render(120)[0]}`);
    await new Promise((resolve) => setTimeout(resolve, 1100));
    writeStatus("running", [{ output: 43_000, total: 108_000 }, { output: 10_000, total: 23_000 }]);
    if (!(await until(() => / · \d+ t\/s$/.test(footer.render(120)[0])))) bad(`no instantaneous rate: ${footer.render(120)[0]}`);
    const live = footer.render(120)[0];
    if (!live.includes("131k")) bad(`the figure did not follow the update: ${live}`);
    const subRate = Number(/ · (\d+) t\/s$/.exec(live)?.[1] ?? 0);
    if (!(subRate > 3_000 && subRate < 6_000)) bad(`rate is not the output delta (~4500/s): ${subRate} in ${live}`);
    // A child that stops running stops contributing at once, and the row returns to
    // exactly the layout it had before its first sample: an unknown rate is absent,
    // never padded, so the right group never shifts by a blank column.
    // A status file that says the run is finished retires it — count included —
    // even though no lifecycle event arrives for it here: only r-gone is left.
    writeStatus("complete", [{ output: 43_000, total: 108_000 }, { output: 10_000, total: 23_000 }]);
    const retired = at(120, head, "ctx 20k/200k (10%) · idle · ⏵ sub 1/5");
    if (!(await until(() => footer.render(120)[0] === retired))) bad(`finished run still counted: ${footer.render(120)[0]}`);
    emit("subagent:async-complete", { id: "r-live" });
    emit("subagent:async-complete", { id: "r-gone" });
    check("row 1 after both runs ended", footer.render(120)[0], at(120, head, "ctx 20k/200k (10%) · idle · sub 0/5"));

    // A /reload replays no lifecycle events for the runs that outlived the previous
    // footer, so session_start re-reads the run tree once: the running runs of this
    // session are counted and watched again, those of another session are not.
    const runsDir = `${process.env.TMPDIR}/pi-subagents-uid-0/async-subagent-runs`;
    for (const [id, owner] of [["r-keep", "'"$repo"'/sess-1.jsonl"], ["r-other", "other-session"]]) {
      mkdirSync(`${runsDir}/${id}`, { recursive: true });
      writeFileSync(`${runsDir}/${id}/status.json`, JSON.stringify({ runId: id, state: "running", sessionId: owner, steps: [] }));
    }
    await events.get("session_start")({}, ctx);
    if (!draw().includes("⏵ sub 1/5")) bad(`session_start did not re-adopt the running run of this session: ${draw()}`);

    const launched = async (input) => {
      const call = { toolName: "subagent", input };
      await events.get("tool_call")(call, ctx);
      return call.input;
    };

    // Active preset comes from the model + thinking match, and picks the per-role route.
    if ((await launched({ agent: "worker", task: "t" })).model !== "'"$qwen_worker"'") bad("qwen worker route not injected");
    if ((await launched({ agent: "explorer", task: "t" })).model !== "'"$qwen_explorer"'") bad("qwen explorer route not injected");
    if ((await launched({ agent: "fixer", model: "provZ/other:low", task: "t" })).model !== "provZ/other:low") bad("explicit model was replaced");
    if ("model" in await launched({ agent: "no-such-role", task: "t" })) bad("unknown agent got a model");
    const other = { toolName: "read", input: {} };
    await events.get("tool_call")(other, ctx);
    if ("model" in other.input) bad("non-subagent tool call was patched");

    // An unknown name reports the valid ones and changes nothing.
    const before = api.changes.length;
    await commands.preset.handler("nope-not-a-preset", ctx);
    if (api.changes.length !== before) bad("unknown preset changed the session");
    const report = notices.at(-1) ?? "";
    if (!report.includes("balanced") || !report.includes("qwen")) bad(`unknown preset report lacks the names: ${report}`);
    if ((await launched({ agent: "worker", task: "t" })).model !== "'"$qwen_worker"'") bad("unknown preset changed the active preset");

    // A known name switches the main session and every later child launch.
    await commands.preset.handler("balanced", ctx);
    if (!api.changes.includes("model:provA/big-model")) bad(`switch missed the main model: ${api.changes}`);
    if (!api.changes.includes("thinking:high")) bad(`switch missed the thinking level: ${api.changes}`);
    if ((await launched({ agent: "worker", task: "t" })).model !== "'"$balanced_worker"'") bad("later child kept the old preset");
    if (!JSON.stringify(await commands.preset.getArgumentCompletions("b")).includes("balanced")) bad("no /preset argument completions");

    // Without presets.json the model is only re-labelled by a model change.
    ctx.model = { provider: "provA", id: "big-model" };
    ctx.thinkingLevel = "medium";
    await events.get("model_select")({}, ctx);
    if (!footer.render(120).join(" ").includes("balanced")) bad("model_select did not re-resolve the preset");

    // /preset is state pi does not have, and balanced and deepseek share one
    // orchestrator route, so the route alone cannot say which was chosen: with
    // nothing persisted no child is stamped, and a persisted choice survives
    // session_start.
    const [chosen] = api.entries;
    if (api.entries.length !== 1 || chosen.type !== "lean-preset" || chosen.data.name !== "balanced") {
      bad(`/preset did not persist its choice: ${JSON.stringify(api.entries)}`);
    }
    const twin = async (history) => {
      const fresh = stub();
      const twinCtx = {
        ...ctx,
        model: { provider: "provA", id: "big-model" },
        thinkingLevel: "high",
        sessionManager: { ...ctx.sessionManager, getEntries: () => history },
      };
      await fresh.events.get("session_start")({}, twinCtx);
      const call = { toolName: "subagent", input: { agent: "worker", task: "t" } };
      await fresh.events.get("tool_call")(call, twinCtx);
      return call.input;
    };
    if ("model" in await twin([])) bad("an ambiguous route stamped a child model");
    const restored = await twin([{ type: "custom", customType: "lean-preset", data: { name: "deepseek" } }]);
    if (restored.model !== "'"$deepseek_worker"'") bad(`the persisted preset was not restored: ${JSON.stringify(restored)}`);

    // Colour must never move a cell. The same footer, in the same state, drawn
    // through a theme that really emits escapes: every line strips back to the
    // plain line it was a moment ago, at the widest row and at the widths where
    // segments have been dropped and the gap between the groups re-padded.
    const strip = (line) => line.replace(/\u001b\[[0-9;]*m/g, "");
    const plain = new Map([120, 60, 40, 22].map((width) => [width, footer.render(width)]));
    coloured = true;
    for (const [width, want] of plain) {
      const lines = footer.render(width);
      if (lines.length !== want.length) bad(`colour changed the row count at ${width}: ${JSON.stringify(lines)}`);
      lines.forEach((line, index) => {
        if (line.length === strip(line).length) bad(`nothing was coloured at ${width}: ${line}`);
        if (strip(line) !== want[index]) bad(`colour changed the ${width} column line: ${JSON.stringify(strip(line))} vs ${JSON.stringify(want[index])}`);
        if (strip(line).length > width) bad(`colour overflowed ${width} columns by ${strip(line).length - width}: ${strip(line)}`);
      });
    }
    coloured = false;

    const bare = stub((await import("'"$bare"'/extensions/lean-footer/index.ts")).default);
    const bareCall = { toolName: "subagent", input: { agent: "fixer" } };
    await bare.events.get("tool_call")(bareCall, ctx);
    if ("model" in bareCall.input) bad("missing presets.json invented a route");
    await bare.commands.preset.handler("qwen", ctx);
    if (bare.api.changes.length) bad("/preset switched models without presets.json");
  '
  [ "$status" -eq 0 ] || fail "pi lean-footer behavior checks failed: $output"
}

# The footer measures cells with pi's own visibleWidth, which pi hands to every
# extension as a virtual module plain node cannot resolve, so a scratch tree needs
# a stub node_modules beside it. Used by the footer tests that build their own.
footer_stub_tui() {
  local stub="$BATS_TEST_TMPDIR/node_modules/@earendil-works/pi-tui"
  mkdir -p "$stub"
  printf '%s\n' '{"name":"@earendil-works/pi-tui","version":"0.0.0","type":"module","main":"index.js"}' >"$stub/package.json"
  cat >"$stub/index.js" <<'EOF'
// Test stub for pi's virtual @earendil-works/pi-tui module: cell widths, nothing else.
const ansi = /\u001b\[[0-9;]*m/g;
const wide = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe6f\uff00-\uff60\uffe0-\uffe6]/;
export function visibleWidth(text) {
  let cells = 0;
  for (const char of String(text).replace(ansi, "")) cells += wide.test(char) ? 2 : 1;
  return cells;
}
export function stripTerminalSequences(text) {
  return String(text).replace(ansi, "");
}
EOF
}

@test "pi lean-footer keeps reporting a child throughput after fs.watch fails on it" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-footer/index.ts"
  local agent="$BATS_TEST_TMPDIR/agent" repo="$BATS_TEST_TMPDIR/repo"
  local run_dir="$BATS_TEST_TMPDIR/tmp/pi-subagents-uid-0/async-subagent-runs/r-poll"
  assert_file_exists "$src"
  footer_stub_tui
  mkdir -p "$agent/extensions/lean-footer" "$repo" "$run_dir"
  cp "$src" "$agent/extensions/lean-footer/index.ts"

  run node --input-type=module -e '
    process.env.AGENT_SANDBOX = "1";
    // The footer resolves pi-subagents async roots through TMPDIR.
    process.env.TMPDIR = "'"$BATS_TEST_TMPDIR"'/tmp";
    const { chmodSync, renameSync, watch, writeFileSync } = await import("node:fs");
    const { default: leanFooter } = await import("'"$agent"'/extensions/lean-footer/index.ts");
    const bad = (why) => { console.error(why); process.exit(1); };
    const session = "'"$repo"'/sess-1.jsonl";
    const dir = "'"$run_dir"'";
    // A run dir with no read permission is how a watch fails for real: EMFILE,
    // EACCES and FSEvents inside a sandbox all end in the same failure, while a
    // file whose name is known inside the dir stays readable.
    const write = (state, output, total) => {
      chmodSync(dir, 0o700);
      writeFileSync(
        `${dir}/.status.tmp`,
        JSON.stringify({ runId: "r-poll", state, sessionId: session, steps: [{ status: state, tokens: { input: total - output, output, total } }] }),
      );
      renameSync(`${dir}/.status.tmp`, `${dir}/status.json`);
      chmodSync(dir, 0o111);
    };
    write("running", 40_000, 100_000);
    let refused = false;
    try {
      watch(dir, { persistent: false }, () => {}).close();
    } catch {
      refused = true;
    }
    if (!refused) {
      chmodSync(dir, 0o700);
      console.log("SKIP fs.watch is not refused on this host, so the fallback path cannot be forced here");
      process.exit(0);
    }
    const events = new Map();
    const bus = new Map();
    let factory = null;
    const ctx = {
      hasUI: true,
      model: { provider: "provA", id: "m" },
      thinkingLevel: "off",
      sessionManager: {
        getEntries: () => [],
        getCwd: () => "'"$repo"'",
        getSessionFile: () => session,
        getSessionId: () => "s-1",
      },
      getContextUsage: () => null,
      ui: { notify: () => {}, setFooter: (fn) => { factory = fn; } },
    };
    leanFooter({
      on: (name, fn) => events.set(name, fn),
      events: { on: (name, fn) => bus.set(name, fn) },
      registerCommand: () => {},
      setModel: async () => true,
      setThinkingLevel: () => {},
      appendEntry: () => {},
      getThinkingLevel: () => "off",
    });
    await events.get("session_start")({}, ctx);
    if (typeof factory !== "function") bad("session_start installed no footer");
    const footer = factory(
      { requestRender: () => {} },
      { fg: (role, text) => text },
      { getGitBranch: () => null, getExtensionStatuses: () => new Map(), onBranchChange: () => () => {} },
    );
    const row = () => footer.render(120)[0];
    const until = async (ready) => {
      for (let waited = 0; waited < 6000; waited += 100) {
        if (ready()) return true;
        await new Promise((resolve) => setTimeout(resolve, 100));
      }
      return false;
    };
    // A rate whatever its unit is spelled as, so a label rename cannot hide the
    // number this test is about.
    const rate = (line) => Number(/(?: · )(\d+)(?: t?o?k?\/s|\/s)(?: |$)/.exec(line)?.[1] ?? 0);
    bus.get("subagent:async-started")({ id: "r-poll", sessionId: session });
    if (!(await until(() => row().includes("100k")))) bad(`the watcher failure lost the child spend: ${row()}`);
    // A real span between the samples, which is what the watcher would have fed.
    await new Promise((resolve) => setTimeout(resolve, 1100));
    write("running", 45_000, 108_000);
    if (!(await until(() => rate(row()) > 0))) bad(`the fs.watch error stopped the throughput: ${row()}`);
    if (!(rate(row()) > 1000 && rate(row()) < 6000)) bad(`the sampled rate is not the 5k delta: ${row()}`);
    // The same file then says the run is finished. It leaves the count and takes
    // its poller with it, with no lifecycle event involved.
    write("complete", 45_000, 108_000);
    if (!(await until(() => row().includes("sub 0/3")))) bad(`finished run still counted: ${row()}`);
    // A poller that outlived the run, or the footer it belongs to, picks this up
    // and revives the figure.
    write("running", 90_000, 200_000);
    footer.dispose();
    await new Promise((resolve) => setTimeout(resolve, 2500));
    if (row().includes("200k")) bad(`the poller outlived the run and the footer: ${row()}`);
    chmodSync(dir, 0o700);
  '
  chmod 700 "$run_dir" 2>/dev/null || true
  [ "$status" -eq 0 ] || fail "lean-footer watcher fallback checks failed: $output"
  [[ "$output" != *"SKIP fs.watch"* ]] || skip "${output#*SKIP }"
}

@test "pi lean-footer adopts only live runs of its own session and marks an unresolved preset" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-footer/index.ts"
  local agent="$BATS_TEST_TMPDIR/agent" repo="$BATS_TEST_TMPDIR/repo"
  assert_file_exists "$src"
  footer_stub_tui
  mkdir -p "$agent/extensions/lean-footer" "$agent/extensions/subagent" "$repo"
  cp "$src" "$agent/extensions/lean-footer/index.ts"
  printf '%s\n' '{"maxActiveAsyncRunsPerSession":5}' >"$agent/extensions/subagent/config.json"
  # Two presets, one orchestrator route: nothing in the route says which was chosen.
  cat >"$agent/presets.json" <<'EOF'
{
  "balanced": { "orchestrator": "provA/big-model:high", "fixer": "provA/medium-model:medium" },
  "deepseek": { "orchestrator": "provA/big-model:high", "fixer": "provC/medium-model:medium" }
}
EOF

  run node --input-type=module -e '
    process.env.AGENT_SANDBOX = "1";
    process.env.TMPDIR = "'"$BATS_TEST_TMPDIR"'/tmp";
    const { mkdirSync, writeFileSync } = await import("node:fs");
    const { default: leanFooter } = await import("'"$agent"'/extensions/lean-footer/index.ts");
    const bad = (why) => { console.error(why); process.exit(1); };
    const session = "'"$repo"'/sess-1.jsonl";
    const runs = `${process.env.TMPDIR}/pi-subagents-uid-0/async-subagent-runs`;
    const write = (id, state, sessionId) => {
      mkdirSync(`${runs}/${id}`, { recursive: true });
      writeFileSync(`${runs}/${id}/status.json`, JSON.stringify({ runId: id, state, ...(sessionId ? { sessionId } : {}), steps: [] }));
    };
    write("r-queued", "queued", session);
    write("r-paused", "paused", session);
    write("r-done", "complete", session);
    write("r-anon", "running", null);
    write("r-other", "running", "other-session");
    // Not our shape at all: `steps` is a number. This file is read from inside the
    // watcher callback, where a thrown TypeError would take the session down.
    mkdirSync(`${runs}/r-bad`, { recursive: true });
    writeFileSync(`${runs}/r-bad/status.json`, JSON.stringify({ runId: "r-bad", state: "running", sessionId: session, steps: 5 }));
    const make = async (history) => {
      const events = new Map();
      let factory = null;
      const ctx = {
        hasUI: true,
        model: { provider: "provA", id: "big-model" },
        thinkingLevel: "high",
        sessionManager: {
          getEntries: () => history,
          getCwd: () => "'"$repo"'",
          getSessionFile: () => session,
          getSessionId: () => "s-1",
        },
        getContextUsage: () => null,
        ui: { notify: () => {}, setFooter: (fn) => { factory = fn; } },
      };
      leanFooter({
        on: (name, fn) => events.set(name, fn),
        events: { on: () => {} },
        registerCommand: () => {},
        setModel: async () => true,
        setThinkingLevel: () => {},
        appendEntry: () => {},
        getThinkingLevel: () => "high",
      });
      await events.get("session_start")({}, ctx);
      if (typeof factory !== "function") bad("session_start installed no footer");
      const footer = factory(
        { requestRender: () => {} },
        { fg: (role, text) => text },
        { getGitBranch: () => null, getExtensionStatuses: () => new Map(), onBranchChange: () => () => {} },
      );
      return () => footer.render(120)[0];
    };
    // A /reload replays no lifecycle events, so the run tree is the only source:
    // queued, paused and the unreadable one are live work this session owns; a
    // finished run, an untagged run and a run belonging to another session are not.
    // The unreadable one is counted and shows no tokens, which is all a file that
    // is not our shape may do.
    const row = await make([]);
    if (!row().includes("⏵ sub 3/5")) bad(`resume did not adopt the live runs of this session: ${row()}`);
    const until = async (needle) => {
      for (let waited = 0; waited < 6000; waited += 100) {
        if (row().includes(needle)) return true;
        await new Promise((resolve) => setTimeout(resolve, 100));
      }
      return false;
    };
    // The watcher an adopted run got is live, and a terminal status retires it
    // without any lifecycle event: only the paused run is left.
    write("r-queued", "complete", session);
    if (!(await until("⏵ sub 2/5"))) bad(`the terminal status did not retire the adopted run: ${row()}`);
    // Two presets share the route, so the shown name is a guess and says so.
    if (!row().includes("balanced? ·")) bad(`an unresolved preset match was drawn as a choice: ${row()}`);
    // /preset is the only thing that can tell the two apart, and it survives resume.
    const chosen = await make([{ type: "custom", customType: "lean-preset", data: { name: "deepseek" } }]);
    if (!chosen().includes("deepseek ·")) bad(`the persisted preset was not restored: ${chosen()}`);
  '
  [ "$status" -eq 0 ] || fail "lean-footer adoption and preset-ambiguity checks failed: $output"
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
  # If this starts failing, protection became real: update docs/agents/ai-stack.md.
  [ "$status" = "allowed" ] \
    || fail "pi can no longer write presets.json (nono says $status): config write protection is now enforced, update docs/agents/ai-stack.md"
}

@test "stored data naming the removed harnesses renders a clean harness config" {
  require_cmd yq
  local out="$BATS_TEST_TMPDIR/chezmoi.yaml" probe="$BATS_TEST_TMPDIR/probe.md"
  # Same guard as the render cases beside this one: chezmoi needs its own config,
  # which a sandbox may not read, and that failure says nothing about the template.
  if ! render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/explorer.md.tmpl" "$probe" '{"host":{"profile":"personal"}}' </dev/null 2>/dev/null; then
    skip "chezmoi cannot render templates here (config unreadable)"
  fi

  # A host that once enabled the removed harnesses still stores them, in the
  # "icon name" form the old prompt wrote. The render must finish and enable
  # nothing for names it no longer knows.
  # --init required: this is a config template using init-only functions.
  if ! chezmoi --source "$REPO_ROOT" execute-template --init \
    --override-data '{"toolchains":{"omp":true,"opencode":true},"agentsSelected":["⚡ omp","🔗 opencode"]}' \
    -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out"; then
    fail "config template failed on stored data naming the removed agents"
  fi

  local rendered dump
  rendered="$(sed -n '/^cacheDir:/,$p' "$out")"
  dump="$(printf '%s\n' "$rendered" | sed -n '/^  toolchains:/,/^  agentsSelected:$/p')"

  # Not exercised here: the stale-answer filter lives in the prompt branch,
  # behind `stdinIsATTY`, and this case renders with </dev/null. What is asserted
  # below is the non-interactive render only.
  #
  # The rendered toolchains map is built from the template's own list, so it must
  # be exactly the surviving set: a removed harness name added back to that list
  # fails here rather than riding through the render unnoticed.
  printf '%s\n' "$rendered" | yq -e '
    .data.toolchains
    | (keys | sort | join(",")) ==
        "ai,claude,cloud,cursor,docker,extra,golang,iac,java,kubernetes,node,paseo,pi,python,rust"
  ' >/dev/null || fail "rendered toolchains are not the surviving set: $dump"

  # No stored agent entry names a removed harness, in the plain name or in the
  # "icon name" form the old prompt wrote: the icon prefix is stripped before the
  # comparison, so either form written back fails this check.
  printf '%s\n' "$rendered" | yq -e '
    .data
    | [ (.agentsSelected // [])[] | sub("^\S+\s+"; "")
        | select(. == "omp" or . == "opencode") ]
    | length == 0
  ' >/dev/null \
    || fail "removed agents are still enabled in the rendered config: $dump"
}

@test "rendered pi role extensions exist in the installed pi npm tree (structural host)" {
  # Absolute entries are the whole isolation story, so they must resolve here;
  # the render-only half of this invariant lives in tests/render.bats, and the
  # nono write-protection tripwire is "nono pi profile leaves the applied pi
  # config writable" in this file.
  local root="$HOME/.config/pi/agent/npm/node_modules"
  [ -d "$root" ] || skip "pi npm tree not installed at $root"
  local out="$BATS_TEST_TMPDIR/pi-extensions" prof role file manifest missing
  mkdir -p "$out"
  # The render needs chezmoi's own config, which a sandbox may not read. Skip there
  # rather than fail: the render-only half of this invariant runs in render.bats,
  # and this case exists to resolve the paths against the installed tree.
  if ! render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/explorer.md.tmpl" "$out/probe.md" '{"host":{"profile":"personal"}}' 2>/dev/null; then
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
  # pi keeps one subagent file (the explorer); the other roles' extension
  # lists reach their sessions through the launcher, so they are checked from the
  # rendered role table below instead of a file that no longer exists.
  workers="$(cd "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" && printf '%s\n' *.md.tmpl | sed 's/\.md\.tmpl$//')"
  for prof in $profiles; do
    for role in $workers; do
      file="$out/pi-$prof-$role.md"
      render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" "{\"host\":{\"profile\":\"$prof\"}}"
      printf '%s\t%s\t%s\n' "$prof" "$role" "$file" >>"$manifest"
    done
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/roles.json.tmpl" "$out/roles-$prof.json" "{\"host\":{\"profile\":\"$prof\"}}"
    missing="$(jq -r '.roles[].extensions[]' "$out/roles-$prof.json" | sort -u |
      while read -r ext; do [ -e "$ext" ] || printf '%s\n' "$ext"; done)"
    [ -z "$missing" ] || fail "launcher role table on $prof names uninstalled extensions: $missing"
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

# The exec path is what Paseo's terminal and command wraps run, and tier_exec is
# the only place its git grants are built: every grant must sit in front of the
# `--` that ends option parsing, a primary checkout must never get its whole .git
# (its hooks and config would then be writable from inside the sandbox), and a
# -readonly tier reads that set instead of writing it.
@test "agent exec grants git's narrow set in front of the -- and never the whole .git" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local home="$BATS_TEST_TMPDIR/home" cfg="$BATS_TEST_TMPDIR/xdg" stub="$BATS_TEST_TMPDIR/bin"
  local repo="$BATS_TEST_TMPDIR/repo" lane="$BATS_TEST_TMPDIR/lane"
  local argv="$BATS_TEST_TMPDIR/nono.argv" cmd_name cmd_path tier path grant common gitdir
  mkdir -p "$stub" "$home" "$cfg" "$repo"

  cat >"$stub/nono" <<'STUB'
#!/bin/sh
: >"$NONO_ARGV"
for a in "$@"; do printf '%s\n' "$a" >>"$NONO_ARGV"; done
STUB
  chmod +x "$stub/nono"
  for cmd_name in uname git jq node sh mkdir cat stat seq sed grep awk tr rm mktemp date readlink head tail sort find nohup env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done
  export NONO_ARGV="$argv"

  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  printf 'a\n' >"$repo/a.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -qm init
  git -C "$repo" worktree add -q "$lane" -b wt/lane HEAD
  # git resolves the cwd, and on macOS a $TMPDIR path arrives as /private/var/...,
  # so the expected paths are compared in the form git itself reports them.
  repo="$(cd "$repo" && pwd -P)"
  lane="$(cd "$lane" && pwd -P)"
  common="$repo/.git"
  gitdir="$(git -C "$lane" rev-parse --absolute-git-dir)"
  [ "$gitdir" != "$common" ] || fail "the linked worktree has no gitdir of its own, so case (c) tests nothing"

  run_tier() {
    cd "$1"
    run env -u AGENT_SANDBOX HOME="$home" PATH="$stub:$PATH" XDG_CONFIG_HOME="$cfg" \
      XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" \
      ENGRAM_PORT=59436 "$bin" exec --tier "$2" -- sh -c true
  }
  # $1 grant flag, $2 path: the pair as it reached nono, read back from the argv.
  granted() { awk -v g="$1" -v p="$2" 'prev == g && $0 == p { hit = 1 } { prev = $0 } END { exit !hit }' "$argv"; }
  narrow() {
    grant=$1
    granted --read "$common" || fail "$2: git's common dir is not read-granted: $(cat "$argv")"
    for path in objects refs logs; do
      granted "$grant" "$common/$path" || fail "$2: $common/$path is not $grant-granted: $(cat "$argv")"
    done
    ! granted --allow "$common" ||
      fail "$2: the whole common dir is writable, so a planted hook or config runs on the host: $(cat "$argv")"
    ! granted --allow "$repo/.git" || fail "$2: the primary .git is writable: $(cat "$argv")"
  }
  # (a) every grant precedes the `--`: behind it nono would read a grant as the
  # command and the wrapped command would never run.
  grant_order() {
    awk '$0 == "--" && sep == 0 { sep = NR } ($0 == "--allow" || $0 == "--read") && sep > 0 { bad = 1 } END { exit bad ? 1 : 0 }' "$argv" ||
      fail "$1: a grant sits behind the -- and would be read as the command: $(cat "$argv")"
    [ "$(awk 'seen { printf "%s ", $0 } $0 == "--" { seen = 1 }' "$argv")" = "sh -c true " ] ||
      fail "$1: what sits behind the -- is not the wrapped command: $(cat "$argv")"
  }

  for tier in worker readonly; do
    case $tier in
    readonly) grant=--read ;;
    *) grant=--allow ;;
    esac

    run_tier "$repo" "$tier"
    [ "$status" -eq 0 ] || fail "agent exec --tier $tier in the primary checkout failed: $stderr"
    grant_order "primary/$tier"
    # (d) a -readonly tier turns every one of the narrow grants into --read, so
    # nothing in the git set is writable from a read-only session.
    narrow "$grant" "primary/$tier"
    if [ "$tier" = readonly ]; then
      ! grep -Fxq -- --allow "$argv" || fail "a -readonly tier still holds an --allow grant: $(cat "$argv")"
    else
      # (c) a primary checkout gets no separate gitdir grant: there its gitdir IS
      # the common dir, and granting it opens .git/hooks and .git/config.
      [ "$(grep -c -Fx -- "$common" "$argv")" = 1 ] ||
        fail "primary/$tier names the common dir more than once, as a grant and as a write: $(cat "$argv")"
    fi

    run_tier "$lane" "$tier"
    [ "$status" -eq 0 ] || fail "agent exec --tier $tier in a lane failed: $stderr"
    grant_order "lane/$tier"
    narrow "$grant" "lane/$tier"
    granted "$grant" "$gitdir" ||
      fail "lane/$tier: the linked worktree's own gitdir ($gitdir) is not $grant-granted, so it cannot commit: $(cat "$argv")"
  done
}

# A wrapped command must look exactly like a session to anything reading its
# environment, so it goes through the same hygiene: marked sandboxed, nono's save
# prompt off, and no inherited host tmux marker. Proven through the stub's own
# environment rather than by reading the launcher.
@test "agent exec hands the wrapped command the agent env hygiene" {
  local bin="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent"
  local home="$BATS_TEST_TMPDIR/home" cfg="$BATS_TEST_TMPDIR/xdg" stub="$BATS_TEST_TMPDIR/bin"
  local env_file="$BATS_TEST_TMPDIR/nono.env" cmd_name cmd_path
  mkdir -p "$stub" "$home" "$cfg"
  printf '#!/bin/sh\nenv >"%s"\n' "$env_file" >"$stub/nono"
  chmod +x "$stub/nono"
  for cmd_name in uname git jq node sh mkdir cat stat seq sed grep awk tr rm mktemp date readlink head tail sort find nohup env; do
    cmd_path="$(command -v "$cmd_name" || true)"
    [ -n "$cmd_path" ] && ln -sf "$cmd_path" "$stub/$cmd_name"
  done

  run env -u AGENT_SANDBOX -u NONO_NO_SAVE_PROMPT HOME="$home" PATH="$stub:$PATH" XDG_CONFIG_HOME="$cfg" TMUX='host-pane' \
    XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" ENGRAM_PORT=59436 \
    "$bin" exec --tier worker -- sh -c true
  [ "$status" -eq 0 ] || fail "agent exec --tier worker failed: $stderr"
  grep -Fxq AGENT_SANDBOX=1 "$env_file" ||
    fail "the wrapped command does not see AGENT_SANDBOX=1: $(grep -E '^(AGENT|NONO|TMUX)' "$env_file" || true)"
  grep -Fxq NONO_NO_SAVE_PROMPT=1 "$env_file" ||
    fail "the wrapped command does not see NONO_NO_SAVE_PROMPT=1: $(grep -E '^(AGENT|NONO|TMUX)' "$env_file" || true)"
  ! grep -q '^TMUX=' "$env_file" || fail "the wrapped command inherited the host tmux marker: $(grep '^TMUX=' "$env_file")"
}
