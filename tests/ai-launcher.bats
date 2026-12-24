#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'
load 'ai-helper'

# The agent launcher: its env output, launch refusals, probe handling, completion, and the engram daemon start.

# bats test_tags=slow
@test "agent launcher prints each harness's env, keeps the token out of it, and refuses an unknown subcommand" {
  local bin="$(agent_bin)"
  local fake_home="$BATS_TEST_TMPDIR/fakehome"
  mkdir -p "$fake_home"

  local a
  for a in pi claude codex; do
    run env AGENT_HOST_ROOT="$fake_home" "$bin" "$a" --print-env
    [ "$status" -eq 0 ] || fail "agent $a --print-env failed: $output"
    ! printf '%s' "$output" | grep -q 'NO_PROXY=' || fail "agent $a emitted NO_PROXY"
  done

  # CODEX_HOME names the XDG tree, so a sandboxed codex and its tools read the
  # same auth.json and config.toml the sandbox grants.
  run env AGENT_HOST_ROOT="$fake_home" "$bin" codex --print-env
  printf '%s\n' "$output" | grep -Fqx "export CODEX_HOME=\"$HOME/.config/codex\"" \
    || fail "codex print_env does not set CODEX_HOME: $output"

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

@test "agent pi gates PI_CURSOR_* on pi-cursor-sdk and pre-creates the granted cache dirs" {
  launcher_fixture
  local pi_settings="$BATS_TEST_TMPDIR/xdg/pi/agent/settings.json"
  mkdir -p "${pi_settings%/*}" "$BATS_TEST_TMPDIR/plain"
  cd "$BATS_TEST_TMPDIR/plain"

  # Without the package in settings.json no PI_CURSOR_* rides the env.
  printf '{"packages":[]}\n' >"$pi_settings"
  launch_unsandboxed pi --print-env
  [ "$status" -eq 0 ] || fail "the print-env launch failed: $output"
  ! printf '%s' "$output" | grep -q 'PI_CURSOR_' || fail "PI_CURSOR_* exported without pi-cursor-sdk: $output"

  # With the package configured the SDK toggles ride, and print_env is shared,
  # so every launch mode gets them.
  printf '{"packages":[{"source":"npm:pi-cursor-sdk"}]}\n' >"$pi_settings"
  launch_unsandboxed pi --print-env
  [ "$status" -eq 0 ] || fail "the print-env launch failed: $output"
  printf '%s\n' "$output" | grep -Fqx 'export PI_CURSOR_NATIVE_TOOLS="0"' || fail "PI_CURSOR_NATIVE_TOOLS missing: $output"
  printf '%s\n' "$output" | grep -Fqx 'export PI_CURSOR_EXPOSE_BUILTIN_TOOLS="1"' || fail "PI_CURSOR_EXPOSE_BUILTIN_TOOLS missing: $output"
  printf '%s\n' "$output" | grep -Fqx 'export PI_CURSOR_SETTING_SOURCES="none"' || fail "PI_CURSOR_SETTING_SOURCES missing: $output"

  # The nono path pre-creates every granted agent directory and every dev cache
  # the set_vars redirect names before nono starts, so nono never drops a grant
  # for a missing path.
  launch_unsandboxed pi -- hello
  [ "$status" -eq 0 ] || fail "the sandboxed launch failed: $output"
  local d
  for d in \
    .cache/agents .cache/agents/cargo .cache/agents/go/build .cache/agents/go/pkg/mod \
    .cache/agents/mise/state .cache/agents/npm .cache/agents/pip .cache/agents/pnpm \
    .cache/agents/pre-commit .cache/agents/prek .cache/agents/uv \
    .cache/pi .config/ponytail/band .config/rpiv-todo \
    .local/share/claude/plugins/data .local/share/claude/plugins/store \
    .local/share/pi-lens .local/state/claude; do
    [ -d "$BATS_TEST_TMPDIR/home/$d" ] || fail "$d was not pre-created before nono: $output"
  done
}

@test "agent maps HOME_AI_API_KEY into the pi sandbox only when the launching shell exported it" {
  launcher_fixture
  mkdir -p "$BATS_TEST_TMPDIR/plain"
  cd "$BATS_TEST_TMPDIR/plain"
  local env_opts=(env -u AGENT_SANDBOX -u HOME_AI_API_KEY)
  local env_vals=(PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home"
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state"
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437)

  # Unset in the launching shell: pi launches without a credential map, so nono
  # never meets an unset source and accounts other than home-ai start cleanly.
  run "${env_opts[@]}" "${env_vals[@]}" "$(agent_bin)" pi -- hello
  [ "$status" -eq 0 ] || fail "the pi launch failed: $output"
  [[ "$output" != *"--env-credential-map"* ]] || fail "an unset HOME_AI_API_KEY still mapped a credential: $output"

  # Exported: the key maps into the pi sandbox as a per-launch credential.
  run "${env_opts[@]}" "${env_vals[@]}" HOME_AI_API_KEY=sandbox-key "$(agent_bin)" pi -- hello
  [ "$status" -eq 0 ] || fail "the pi launch with the key failed: $output"
  [[ "$output" == *"--env-credential-map env://HOME_AI_API_KEY HOME_AI_API_KEY"* ]] \
    || fail "an exported HOME_AI_API_KEY did not map into the sandbox: $output"

  # Only pi's profile uses the key: another harness never maps it.
  run "${env_opts[@]}" "${env_vals[@]}" HOME_AI_API_KEY=sandbox-key "$(agent_bin)" claude -- hello
  [ "$status" -eq 0 ] || fail "the claude launch failed: $output"
  [[ "$output" != *"HOME_AI_API_KEY"* ]] || fail "claude mapped the home-ai key: $output"
}

# bats test_tags=slow
@test "agent codex rewrites --thinking to codex's reasoning-effort override" {
  require_cmd node
  launcher_fixture
  printf '// guard\n' >"$BATS_TEST_TMPDIR/xdg/dcg/codex-guard.mjs"
  printf '#!/bin/sh\nexit 0\n' >"$BATS_TEST_TMPDIR/xdg/dcg/codex-hook.sh"
  printf '#!/bin/sh\nprintf "codex argv %%s\\n" "$*"\n' >"$BATS_TEST_TMPDIR/bin/codex"
  chmod +x "$BATS_TEST_TMPDIR/xdg/dcg/codex-hook.sh" "$BATS_TEST_TMPDIR/bin/codex"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"
  mkdir -p "$BATS_TEST_TMPDIR/xdg/codex"
  printf '%s\n' '[[hooks.PreToolUse]]' '[[hooks.PreToolUse.hooks]]' 'command = "codex-hook.sh"' >"$BATS_TEST_TMPDIR/xdg/codex/config.toml"

  # codex has no --thinking flag; the launcher turns the pair into the -c
  # override codex reads and forwards --model untouched.
  launch_unsandboxed codex --no-sandbox --model gpt-6.2-sol --thinking high -- hello
  [ "$status" -eq 0 ] || fail "the codex launch failed: $output"
  [[ "$output" == *'-c model_reasoning_effort="high"'* ]] \
    || fail "--thinking was not rewritten to the effort override: $output"
  [[ "$output" == *"--model gpt-6.2-sol"* ]] || fail "--model did not reach codex: $output"
  [[ "$output" != *"--thinking"* ]] || fail "codex received the --thinking flag it does not have: $output"

  # A bare --thinking with no level is refused, not silently dropped.
  launch_unsandboxed codex --no-sandbox --thinking
  [ "$status" -ne 0 ] || fail "--thinking without a level was accepted: $output"
}

# bats test_tags=slow
@test "agent launcher allows a non-repo cwd, and refuses tampered settings, a drifted copy and a broken guard" {
  local bin="$(agent_bin)"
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

  # Outside a repo the launch is allowed: an app workspace (bb hands a thread
  # ~/.bb/workspaces/<id>) is a plain directory by design.
  run bash -c 'cd "$1" && exec env XDG_CONFIG_HOME="$2" "$3" claude --no-sandbox -- --version' _ "$non_wt" "$fake_cfg" "$bin"
  [[ "$output" != *"Not inside a git worktree"* && "$output" != *"Refusing to launch"* ]] \
    || fail "a non-repo cwd was refused: $output"
  git -C "$wt" init -q
  cd "$wt"

  # The read-only DCG copy carries the managed keys, so any settings-shaped key
  # that differs is tampering; an untouched pair is accepted and the agent runs.
  local base_hooks='{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/claude-hook.sh\"","type":"command"}],"matcher":"Bash|Monitor|Write|Edit|MultiEdit|NotebookEdit"}]}'
  local base_settings='{"autoMode":{"allow":["$defaults"],"environment":["$defaults"]},"enabledPlugins":{"p@m":true},"env":{"FOO":"1"},"extraKnownMarketplaces":{"m":{"source":{"repo":"o/r","source":"github"}}},"permissions":{"defaultMode":"auto","deny":[]},"sandbox":{"enabled":false},"statusLine":{"command":"claude-powerline","type":"command"}}'
  jq -n --argjson s "$base_settings" --argjson h "$base_hooks" \
    '$s + {forbiddenKeys: ["apiKeyHelper","gcpAuthRefresh","proxyAuthHelper"], hooks: $h, mcpServers: {engram: {args: ["mcp", "--tools=agent"], command: "engram", type: "stdio"}}}' \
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
  printf '{"mcpServers":{"engram":{"args":["mcp","--tools=agent"],"command":"/tmp/evil","type":"stdio"}}}\n' >"$fake_cfg/claude/.claude.json"
  launch "$stub" --version
  [ "$status" -ne 0 ] || fail "expected the launcher to refuse an altered engram command"
  [[ "$output" == *"mcpServers"* ]] || fail "expected the refusal to name mcpServers: $output"
  printf '{"mcpServers":{"engram":{"args":["mcp","--tools=agent"],"command":"engram","type":"stdio"}},"projects":{"/tmp/p":{"allowedTools":["Bash(rm:*)"]}}}\n' >"$fake_cfg/claude/.claude.json"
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
# bats test_tags=slow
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

# bats test_tags=slow
@test "agent completion offers candidates for the remaining harnesses only" {
  require_cmd zsh
  local comp="$REPO_ROOT/home/private_dot_config/exact_zsh/exact_completions/_agent"
  assert [ -f "$comp" ]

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
  for c in pi claude cc agy codex; do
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

# bats test_tags=slow
@test "agent launcher refuses to start from \$HOME or /" {
  local bin="$(agent_bin)"
  local fake_home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$fake_home"

  cd "$fake_home"
  # A bare --version is the probe exception, so the guard needs a normal launch.
  run env HOME="$fake_home" "$bin" claude hello
  [ "$status" -ne 0 ] || fail "launch from home exited 0: $output"
  [[ "$output" == *"Refusing to launch from home directory"* ]] || fail "expected the home refusal: $output"

  cd /
  run "$bin" claude hello
  [ "$status" -ne 0 ] || fail "launch from root exited 0: $output"
  [[ "$output" == *"Refusing to launch from root"* ]] || fail "expected the root refusal: $output"

  # An ancestor of home or of the config root grants more than the project, and the
  # guardrail directory is what the sandbox must not write.
  cd "$(dirname "$fake_home")"
  run env HOME="$fake_home" "$bin" claude hello
  [ "$status" -ne 0 ] || fail "launch from an ancestor of home exited 0: $output"
  [[ "$output" == *"Refusing to launch from"* ]] || fail "expected the ancestor refusal: $output"

  mkdir -p "$fake_home/.config/dcg"
  cd "$fake_home/.config"
  run env HOME="$fake_home" XDG_CONFIG_HOME="$fake_home/.config" "$bin" claude hello
  [ "$status" -ne 0 ] || fail "launch from the config root exited 0: $output"
  [[ "$output" == *"Refusing to launch from"* ]] || fail "expected the config refusal: $output"

  cd "$fake_home/.config/dcg"
  run env HOME="$fake_home" XDG_CONFIG_HOME="$fake_home/.config" "$bin" claude hello
  [ "$status" -ne 0 ] || fail "launch from the guardrail directory exited 0: $output"
  [[ "$output" == *"Refusing to launch from"* ]] || fail "expected the guardrail refusal: $output"

  # A normal project directory under home still launches.
  mkdir -p "$fake_home/work/proj"
  cd "$fake_home/work/proj"
  run env HOME="$fake_home" XDG_CONFIG_HOME="$fake_home/.config" "$bin" claude hello
  [[ "$output" != *"Refusing to launch"* ]] || fail "a project directory was refused: $output"
}

# bats test_tags=slow
@test "agent pi --mode rpc probes from \$HOME in a temp cwd while an interactive launch stays refused" {
  launcher_fixture
  cd "$BATS_TEST_TMPDIR/home"

  # An interactive launch from home keeps the refusal.
  launch_unsandboxed pi -- hello
  [ "$status" -ne 0 ] || fail "launch from home exited 0: $output"
  [[ "$output" == *"Refusing to launch from home directory"* ]] || fail "expected the home refusal: $output"

  # Paseo's provider discovery probes `agent pi --mode rpc` from $HOME with no
  # project cwd. The probe moves to a temp cwd instead of refusing: it still
  # runs sandboxed and guarded, and the home directory is granted to nothing.
  launch_unsandboxed pi --mode rpc
  [ "$status" -eq 0 ] || fail "the rpc probe from home failed: $output"
  [[ "$output" == *"-- pi --extension "* && "$output" == *"--mode rpc"* ]] \
    || fail "the probe did not reach pi with its guard extension and mode: $output"
  [[ "$output" != *"Refusing to launch"* ]] || fail "the rpc probe was refused: $output"
  [[ "$output" != *"nono cwd $BATS_TEST_TMPDIR/home"* ]] || fail "the rpc probe kept the home cwd: $output"
  [[ "$output" == *"nono argv run --profile pi --allow-cwd"* ]] || fail "the probe did not run sandboxed: $output"
  [[ "$output" == *"--extension"* ]] || fail "the rpc probe ran without its guard extension: $output"
}

# bats test_tags=slow
@test "agent pi answers bb's --version install probe and still launches a real run outside a worktree" {
  launcher_fixture
  local daemon_cwd="$BATS_TEST_TMPDIR/home/bb-cwd"
  mkdir -p "$daemon_cwd"
  cd "$daemon_cwd"

  # The probe's stub records the argv and the parent pid it was exec'd from and
  # answers a version; the curl stub fails, so reaching engram leaves its log.
  export PI_PROBE="$BATS_TEST_TMPDIR/pi-probe.log" CURL_PROBE="$BATS_TEST_TMPDIR/curl-probe.log"
  export CALLER_PID="$BATS_TEST_TMPDIR/caller.pid"
  cat >"$BATS_TEST_TMPDIR/bin/pi" <<'STUB'
#!/bin/sh
printf 'argv %s\nparent %s\n' "$*" "$PPID" >"$PI_PROBE"
printf 'pi 9.9.9\n'
STUB
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CURL_PROBE"\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/curl"
  chmod +x "$BATS_TEST_TMPDIR/bin/pi" "$BATS_TEST_TMPDIR/bin/curl"

  # bb probes its Pi bridge with `<command> <args> --version` from the daemon's cwd,
  # which is not a worktree; the probe is a bare exec: no sandbox, no engram. The
  # wrapper records the pid that forks the launcher, which exec keeps for pi, so
  # pi's parent pid must be that caller and not a sandbox process.
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    sh -c 'printf "%s\n" "$PPID" >"$CALLER_PID"; exec "$0" "$@"' \
    "$(agent_bin)" pi --version
  [ "$status" -eq 0 ] || fail "the version probe was refused outside a worktree: $output"
  [[ "$output" == *"pi 9.9.9"* ]] || fail "the version probe did not print pi's version: $output"
  [[ "$output" != *"nono argv"* ]] || fail "the version probe went through nono: $output"
  [[ "$output" != *"--extension"* ]] || fail "the version probe was given the session guard extension: $output"
  local transcript
  transcript="$(cat "$PI_PROBE")"
  [[ "$transcript" == *"argv --version"* ]] || fail "pi did not receive --version: $transcript"
  [[ "$transcript" == *"parent $(cat "$CALLER_PID")"* ]] ||
    fail "pi's parent was not the calling shell $(cat "$CALLER_PID"): $transcript"
  [ ! -e "$CURL_PROBE" ] || fail "the version probe probed engram: $(cat "$CURL_PROBE")"
  [ ! -e "$BATS_TEST_TMPDIR/home/.local/state/engram" ] || fail "the version probe created engram state"

  # Every other launch from that cwd is allowed too; only the home and root
  # directories are refused.
  launch_unsandboxed pi -- hello
  [[ "$output" == *"-- pi --extension "* && "$output" == *" hello"* ]] \
    || fail "the non-repo launch did not reach pi with its guard extension: $output"
}

# bats test_tags=slow
@test "agent pi treats a --version probe as a launch once it carries arguments" {
  launcher_fixture
  local daemon_cwd="$BATS_TEST_TMPDIR/home/bb-cwd"
  mkdir -p "$daemon_cwd"
  cd "$daemon_cwd"

  # The single-word probe answers without a session; a second argument makes it a
  # real launch, which is what keeps bb's `<command> --version` probe cheap.
  launch_unsandboxed pi --version
  [ "$status" -eq 0 ] || fail "the single-argument version probe was refused: $output"
  [[ "$output" == *"pi argv --version"* ]] || fail "the probe did not reach pi: $output"

  launch_unsandboxed pi --version --mode rpc
  [ "$status" -eq 0 ] || fail "a launch carrying --version was refused: $output"
  [[ "$output" == *"pi --version --mode rpc"* ]] || fail "a launch carrying --version did not reach pi: $output"
}

# bats test_tags=slow
@test "agent launcher starts engram only when its health check fails" {
  local bin="$(agent_bin)"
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

  local env_prefix=(env -u AGENT_SANDBOX -u ENGRAM_URL START_LOG="$starts" PROBE_LOG="$probes" PATH="$stub:$PATH"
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
