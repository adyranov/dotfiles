#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'
load 'ai-helper'

# Agent sandboxes: nono grants for lanes, bridges and worktrees, container detection, and the live sandbox probes against the applied host.

# bats test_tags=slow
@test "agent launcher fails closed without node, jq or nono, and treats WSL plus dockerenv as a container" {
  local bin="$(agent_bin)"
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
  thin_path "$BATS_TEST_TMPDIR/no-node-bin" uname git tput readlink sh bash jq
  run env PATH="$BATS_TEST_TMPDIR/no-node-bin" XDG_DATA_HOME="$BATS_TEST_TMPDIR/empty-data" \
    XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected the launcher to fail closed when node is missing"
  [[ "$output" == *"node"* ]] || fail "expected the refusal to mention node: $output"

  thin_path "$BATS_TEST_TMPDIR/no-jq-bin" uname git tput readlink sh bash node env
  run env PATH="$BATS_TEST_TMPDIR/no-jq-bin" XDG_CONFIG_HOME="$fake_cfg" "$bin" claude --no-sandbox -- --version
  [ "$status" -ne 0 ] || fail "expected the launcher to fail closed when jq is missing"
  [[ "$output" == *"jq"* ]] || fail "expected the refusal to mention jq: $output"

  # Off a container the container is not a boundary, so a missing nono must refuse.
  thin_path "$BATS_TEST_TMPDIR/no-nono-bin" uname git tput readlink sh bash jq node awk grep tr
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

# bats test_tags=slow
@test "agent launcher trusts an inherited sandbox only through the read-only canary" {
  local bin="$(agent_bin)"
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

# bats test_tags=slow
@test "agent pi grants bb's bridge socket to the sandbox" {
  launcher_fixture
  # An operator shell exporting the home-ai key must not leak a credential map
  # into the argv this test asserts carries none.
  unset HOME_AI_API_KEY
  local dir="$BATS_TEST_TMPDIR/bridge" sock
  mkdir -p "$dir"
  sock="$dir/channel.sock"
  python3 - "$sock" <<'PYEOF'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
PYEOF
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    BB_PI_BRIDGE_CHANNEL="$sock" \
    "$(agent_bin)" pi -- hello
  [ "$status" -eq 0 ] || fail "the bridged launch failed: $output"
  [[ "$output" == *"--allow-unix-socket $sock"* ]] || fail "the bridge socket was not granted: $output"
  # No token in the environment, so no credential is mapped and nothing is injected.
  [[ "$output" != *"--env-credential-map"* ]] || fail "a launch without a bridge token mapped one: $output"

  # The bridge settles each run against its session directory, so it needs write
  # access there as well.
  mkdir -p "$dir/sessions"
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    BB_PI_BRIDGE_CHANNEL="$sock" BB_PI_BRIDGE_SESSION_DIR="$dir/sessions" \
    "$(agent_bin)" pi -- hello
  [ "$status" -eq 0 ] || fail "the bridged launch with a session dir failed: $output"
  [[ "$output" == *"--allow $dir/sessions"* ]] || fail "the session directory was not granted: $output"

  # bb itself passes the directory as an argument and sets no env var; the launcher
  # creates it, since nono drops a grant whose path does not exist.
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    BB_PI_BRIDGE_CHANNEL="$sock" BB_THREAD_STORAGE="$dir/thread-storage" \
    "$(agent_bin)" pi --mode rpc --session-dir "$dir/arg-sessions" -- hello
  [ "$status" -eq 0 ] || fail "the bridged launch with --session-dir failed: $output"
  [[ "$output" == *"--allow $dir/arg-sessions"* ]] || fail "the --session-dir argument was not granted: $output"
  [ -d "$dir/arg-sessions" ] || fail "the --session-dir target was not created before the sandbox started"
  [[ "$output" == *"--allow $dir/thread-storage"* ]] || fail "the thread's bb storage was not granted: $output"

  # `*_TOKEN` strips the bridge token from the child env, so the launcher injects this
  # one value as a credential rather than widening the deny list.
  run env -u AGENT_SANDBOX PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" XDG_STATE_HOME="$BATS_TEST_TMPDIR/home/.local/state" \
    XDG_DATA_HOME="$BATS_TEST_TMPDIR/home/.local/share" ENGRAM_PORT=59437 \
    BB_PI_BRIDGE_CHANNEL="$sock" BB_PI_BRIDGE_SESSION_DIR="$dir/sessions" \
    BB_PI_BRIDGE_CHANNEL_TOKEN=session-token \
    "$(agent_bin)" pi -- hello
  [ "$status" -eq 0 ] || fail "the bridged launch with a token failed: $output"
  [[ "$output" == *"--env-credential-map env://BB_PI_BRIDGE_CHANNEL_TOKEN BB_PI_BRIDGE_CHANNEL_TOKEN"* ]] \
    || fail "the bridge token was not mapped into the sandbox: $output"
}

# bats test_tags=slow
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

# bats test_tags=slow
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

# bats test_tags=slow
@test "nono why denies writes to the host-executed caches and reads of shell history" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(applied_data -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -d "$HOME/.config/nono/profiles" ] || fail "the ai toolchain is enabled and nono installed, but ~/.config/nono/profiles is missing"
  local f
  for f in "$HOME/.config/nono/profiles"/*.json; do
    [ -f "$f" ] || continue
    # validate resolves the whole extends chain — the pack, mise-dev, agent-base
    # and agent-network — so one pass covers schema and composition together.
    nono profile validate "$f" >/dev/null 2>&1 || fail "nono profile validate failed: $f"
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
      assert [ -f "$path" ]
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

# bats test_tags=slow
@test "the live nono sandbox hides ~/.ssh and blocks writes to the dcg canary" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(applied_data -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
  if [ ! -d "$HOME/.config/nono/packages/nolabs-ai/pi" ]; then
    [ -z "${CI:-}" ] || fail "pi pack missing in CI: nono pull failed or was skipped"
    skip "pi pack not pulled"
  fi
  local tout
  tout="$(command -v gtimeout || command -v timeout || true)"
  [ -n "$tout" ] || skip "no timeout binary"

  assert [ -f "$HOME/.config/dcg/sandbox-ro-canary" ]
  [ -f "$HOME/.ssh/config" ] || skip "~/.ssh/config absent; cannot verify SSH read denial"
  local runtime_dir="$BATS_TEST_TMPDIR/runtime"
  mkdir -p "$runtime_dir"
  # No HOME_AI_API_KEY here on purpose: the pi profile carries no env credential,
  # so the sandbox must start cleanly without the key exported.
  run "$tout" 20 env XDG_RUNTIME_DIR="$runtime_dir" NONO_NO_SAVE_PROMPT=1 nono run --profile pi --allow-cwd -- \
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

# bats test_tags=slow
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
    run bash -c 'cd "$1" && "$2" 30 env XDG_RUNTIME_DIR="$3" NONO_NO_SAVE_PROMPT=1 nono run -s --profile "$4" --allow-cwd -- \
      sh -c "git status --short && git config --list >/dev/null && node --version >/dev/null && echo smoke-ok"' \
      _ "$repo" "$tout" "$runtime_dir" "$agent"
    [[ "$output" == *"smoke-ok"* ]] || fail "$agent sandbox: the git/node smoke failed: $output"
  done
  if [ "$ran" -ne 1 ]; then
    [ -z "${CI:-}" ] || fail "no agent pack pulled in CI: nono pull failed or was skipped"
    skip "no agent pack pulled"
  fi
}

# bats test_tags=slow
@test "nono pi profile grants state-dir session writes and neither ~/.claude nor a retired path" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  [ "$(applied_data -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
  require_cmd nono ai
  [ -z "${AGENT_SANDBOX:-}" ] || skip "nested sandbox: the live nono probe is host-authoritative"
  if [ ! -d "$HOME/.config/nono/packages/nolabs-ai/pi" ]; then
    [ -z "${CI:-}" ] || fail "pi pack missing in CI: nono pull failed or was skipped"
    skip "pi pack not pulled"
  fi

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

  # ~/.pi-lens is a symlink, so the grant must name its target tree beside the
  # link, and the home-ai key must never ride the profile: nono fails closed on
  # an env_credentials source the launching shell did not export.
  jq -e --arg p "$HOME/.local/share/pi-lens" '(.filesystem.allow // []) | index($p) != null' \
    "$HOME/.config/nono/profiles/pi.json" >/dev/null || fail "the applied pi profile does not grant $HOME/.local/share/pi-lens"
  jq -e --arg p "$HOME/.local/share/paseo/config.json" '(.filesystem.read_file // []) | index($p) != null' \
    "$HOME/.config/nono/profiles/pi.json" >/dev/null || fail "the applied pi profile cannot read paseo config.json"
  jq -e '(. | has("env_credentials")) | not' "$HOME/.config/nono/profiles/pi.json" >/dev/null \
    || fail "the applied pi profile renders an env credential"
}

# bats test_tags=slow
@test "the applied pi config is still writable inside its own sandbox" {
  # No ai-toolchain gate, unlike the probes above: what this reads is the applied
  # nono profile and the applied config, and both are guarded below.
  [ "$(applied_data -r '.host.type // ""')" != "ephemeral" ] || skip "ephemeral container host"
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
