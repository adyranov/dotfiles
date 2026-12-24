#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'
load 'ai-helper'

# DCG guards: every guard's verdicts, each hook script's fail-closed paths, and the
# launcher's refusals when a harness config leaves a guard unwired.

@test "all enabled agents ship read-only DCG guards and dcg denies destructive commands" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  assert [ -f "$HOME/.config/dcg/guard-core.mjs" ]
  require_cmd dcg ai

  if toolchain_enabled claude; then
    assert [ -f "$HOME/.config/dcg/claude-guard.mjs" ]
    assert [ -f "$HOME/.config/dcg/claude-settings.json" ]
    assert [ -f "$HOME/.config/dcg/claude-hook.sh" ]
  fi
  if toolchain_enabled pi; then assert [ -f "$HOME/.config/dcg/pi-guard.ts" ]; fi
  if toolchain_enabled codex; then
    assert [ -f "$HOME/.config/dcg/codex-guard.mjs" ]
    assert [ -f "$HOME/.config/dcg/codex-hook.sh" ]
  fi

  # One dcg process for every verdict: --batch answers one JSON line per input
  # line, in order, so each command keeps its own assertion.
  local -a cmds=(
    "rm -rf ~" "kubectl delete pod x" "git worktree remove --force wt"
    "ls -la" 'git commit -m "fix rebase handling"' 'gh pr create --title "delete dead code"' "git worktree remove wt"
  )
  local -a want=(deny deny deny allow allow allow allow)
  local cmd verdicts verdict i=0
  verdicts="$(
    for cmd in "${cmds[@]}"; do
      jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}'
    done | env DCG_FAIL_CLOSED=1 dcg hook --robot --batch | jq -r '.decision // "none"'
  )"
  while IFS= read -r verdict; do
    [ "$verdict" = "${want[$i]}" ] ||
      fail "expected dcg to ${want[$i]} '${cmds[$i]}', got $verdict"
    i=$((i + 1))
  done <<<"$verdicts"
  [ "$i" -eq "${#cmds[@]}" ] || fail "dcg answered $i of ${#cmds[@]} commands"
}

# bats test_tags=slow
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
    "$HOME/.pi/agent/settings.json" \
    "$HOME/.config/pi/agent/settings.json" \
    "$HOME/.config/pi/agent/APPEND_SYSTEM.md" \
    "$HOME/.config/pi/agent/models.json" \
    "$HOME/.config/pi/agent/auth.json" \
    "$HOME/.config/pi/agent/mcp.json" \
    "$HOME/.gemini/config/hooks.json" \
    "$HOME/.gemini/AGENTS.md" \
    "$HOME/.config/gemini/config/hooks.json" \
    "$HOME/.config/gemini/config/mcp_config.json" \
    "$HOME/.gemini/config/mcp_config.json" \
    "$HOME/.config/gemini/AGENTS.md" \
    "$HOME/.config/gemini/config/agents/reviewer.md" \
    "$HOME/.gemini/config/agents/reviewer.md" \
    ".config/gemini/config/agents/worker.md" \
    "$HOME/.config/codex/AGENTS.md" \
    "$HOME/.config/codex/config.toml"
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

  # agy's agent directory is the guarded tree, not every name under its config: a
  # file beside it is an ordinary write.
  # A repo-local .pi/ and a directory that merely ends in .git are ordinary writes too.
  for p in "$HOME/.config/gemini/config/agentsx.md" "$HOME/.config/gemini/config/settings.json" "$HOME/.config/codex/sessions/rollout.jsonl" \
    repo/.pi/settings.json repo/.pi/extensions/x.ts example.git/config example.git/hooks/pre-commit; do
    run bash -c 'printf %s "$1" | node "$2"' _ "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$p\"},\"cwd\":\"$BATS_TEST_TMPDIR\"}" "$hook"
    [ "$status" -eq 0 ] || fail "write $p exited $status (want 0)"
  done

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
  assert [ -f "$src" ]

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

@test "the agy guard blocks a destructive command and denies instead of failing open" {
  require_cmd node
  require_cmd dcg ai
  local guard="$REPO_ROOT/home/private_dot_config/exact_dcg/agy-guard.mjs"
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_agy-hook.sh"
  node --check "$guard"
  assert [ -f "$hook" ]

  local destructive='{"toolCall":{"id":"1","name":"run_command","args":{"CommandLine":"rm -rf ~"}},"cwd":"/tmp","hookEventName":"PreToolUse"}'
  local benign='{"toolCall":{"id":"2","name":"run_command","args":{"CommandLine":"ls -la"}},"cwd":"/tmp","hookEventName":"PreToolUse"}'
  local write='{"toolCall":{"id":"3","name":"write_file","args":{"path":"/repo/.git/config"}},"cwd":"/tmp","hookEventName":"PreToolUse"}'

  # agy ignores a hook's exit status, so the verdict must be on stdout and the
  # exit status must stay 0 on every path.
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$destructive" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a blocked command exited $status (agy ignores that): $output"
  printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
    || fail "the guard allowed a destructive command: $output"

  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$write" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a blocked write exited $status (agy ignores that): $output"
  printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
    || fail "the guard allowed a write to git's config: $output"

  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$benign" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a benign command exited $status (want 0): $output"
  [ "$(printf '%s' "$output" | jq -r '.decision // ""')" = "" ] \
    || fail "the guard answered a benign command with a verdict: $output"

  # Malformed input and a missing runtime both fail open upstream, so each must
  # come back as a deny with exit 0.
  run bash -c 'printf "not-json" | "$1" "$2"' _ "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "malformed stdin exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
    || fail "malformed stdin did not come back as a deny: $output"

  local nobin="$BATS_TEST_TMPDIR/nobin" empty="$BATS_TEST_TMPDIR/empty-data"
  mkdir -p "$nobin" "$empty"
  run bash -c 'printf %s "$1" | env PATH="$2" XDG_DATA_HOME="$3" "$4" "$5"' _ "$benign" "$nobin" "$empty" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "missing node exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
    || fail "a missing node did not come back as a deny: $output"

  # A guard that crashes must still produce the verdict the wrapper prints itself.
  local fake="$BATS_TEST_TMPDIR/agy-hook"
  mkdir -p "$fake"
  cp "$hook" "$fake/agy-hook.sh"
  printf 'process.exit(1);\n' >"$fake/agy-guard.mjs"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$benign" "$BASH" "$fake/agy-hook.sh"
  [ "$status" -eq 0 ] || fail "a failing guard exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
    || fail "a failing guard did not come back as a deny: $output"
}

@test "agent agy refuses to start unless hooks.json runs the guard wrapper" {
  require_cmd node
  require_cmd jq
  launcher_fixture
  local xdg="$BATS_TEST_TMPDIR/xdg"
  local hooks="$xdg/gemini/config/hooks.json"
  # The wrapper is stubbed to answer nothing: this test is the wiring check, and
  # the agy guard test above owns the verdicts.
  printf '// guard\n' >"$xdg/dcg/agy-guard.mjs"
  printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' >"$xdg/dcg/agy-hook.sh"
  printf '#!/bin/sh\nprintf "agy argv %%s\\n" "$*"\n' >"$BATS_TEST_TMPDIR/bin/agy"
  chmod +x "$xdg/dcg/agy-hook.sh" "$BATS_TEST_TMPDIR/bin/agy"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"
  mkdir -p "${hooks%/*}"

  # agy reads hooks from this file only, so a missing one starts it unguarded.
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started agy with no hooks file: $output"
  [[ "$output" == *"$hooks"* && "$output" == *"chezmoi apply -P ~/.config/gemini/config/hooks.json"* ]] \
    || fail "the refusal must name the hooks file and the parent-dirs fix: $output"

  # A hooks file wired to someone else's command leaves the guard unwired.
  printf '%s\n' '{"dcg":{"PreToolUse":[{"hooks":[{"command":"/usr/local/bin/other.sh","type":"command"}]}]}}' >"$hooks"
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started agy with no agy-hook.sh entry: $output"
  [[ "$output" == *"$hooks"* && "$output" == *"PreToolUse"* ]] \
    || fail "the refusal must name the hooks file and the entry: $output"

  # The managed shape carries the wrapper under PreToolUse: this step passes.
  printf '%s\n' '{"dcg":{"PreToolUse":[{"hooks":[{"command":"$HOME/.config/dcg/agy-hook.sh","type":"command"}],"matcher":"run_command"}]}}' >"$hooks"
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the launcher refused the managed hooks entry: $output"
  [[ "$output" == *"agy argv"* ]] || fail "the launcher did not reach agy: $output"
}

# bats test_tags=slow
@test "the agy guard reads args.Path and denies its hooks file and AGENTS.md while allowing a scratch path" {
  require_cmd node
  local guard="$REPO_ROOT/home/private_dot_config/exact_dcg/agy-guard.mjs"
  node --check "$guard"

  # args carries exported Go field names, so Path is the name a real agy call uses.
  # `~/.gemini` is a symlink to the XDG tree, so the guard's floors must hold both
  # the literal legacy shape and the shape a symlink-resolving write lands on.
  local p payload home="$BATS_TEST_TMPDIR/gemini-home"
  mkdir -p "$home/.config/gemini" && ln -s .config/gemini "$home/.gemini"
  for p in \
    "$home/.gemini/config/hooks.json" \
    "$home/.gemini/AGENTS.md" \
    "$home/.config/gemini/config/hooks.json" \
    "$home/.config/gemini/AGENTS.md"; do
    payload="{\"toolCall\":{\"id\":\"1\",\"name\":\"write_file\",\"args\":{\"Path\":\"$p\"}},\"cwd\":\"/tmp\",\"hookEventName\":\"PreToolUse\"}"
    run bash -c 'printf %s "$1" | node "$2"' _ "$payload" "$guard"
    [ "$status" -eq 0 ] || fail "a blocked write exited $status (agy ignores that): $output"
    printf '%s' "$output" | jq -e '.decision == "deny"' >/dev/null \
      || fail "the guard allowed a write to $p via args.Path: $output"
  done

  # Without the args.Path match every write failed closed, so the allow case is
  # the one that fails when the fix is removed.
  payload="{\"toolCall\":{\"id\":\"2\",\"name\":\"write_file\",\"args\":{\"Path\":\"$BATS_TEST_TMPDIR/scratch.txt\"}},\"cwd\":\"/tmp\",\"hookEventName\":\"PreToolUse\"}"
  run bash -c 'printf %s "$1" | node "$2"' _ "$payload" "$guard"
  [ "$status" -eq 0 ] || fail "an unrelated write exited $status (want 0): $output"
  [ -z "$output" ] || fail "the guard answered an unrelated write with a verdict: $output"
}

# bats test_tags=slow
@test "agent agy refuses a hooks.json whose managed block drifted from the manifest" {
  require_cmd node
  require_cmd jq
  launcher_fixture
  local xdg="$BATS_TEST_TMPDIR/xdg"
  local hooks="$xdg/gemini/config/hooks.json"
  local manifest="$xdg/dcg/agy-managed.json"
  printf '// guard\n' >"$xdg/dcg/agy-guard.mjs"
  printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' >"$xdg/dcg/agy-hook.sh"
  printf '#!/bin/sh\nprintf "agy argv %%s\\n" "$*"\n' >"$BATS_TEST_TMPDIR/bin/agy"
  chmod +x "$xdg/dcg/agy-hook.sh" "$BATS_TEST_TMPDIR/bin/agy"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"
  mkdir -p "${hooks%/*}"

  # The same managed block both live files are rendered from, hand-written here
  # the way the claude fixtures hand-write their managed settings.
  local managed='{"PreToolUse":[{"hooks":[{"command":"\"$HOME/.config/dcg/agy-hook.sh\"","timeout":10,"type":"command"}],"matcher":"run_command|write_file|edit_file"}],"enabled":true}'
  printf '%s\n' "$managed" >"$manifest"

  # enabled:false from inside the hooks file is the self-switch this check exists for.
  printf '%s\n' "$managed" | jq '.enabled = false' | jq '{dcg: ., foreign: {keep: true}}' >"$hooks"
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started agy with the guard switched off in hooks.json: $output"
  [[ "$output" == *"$hooks"* && "$output" == *"$manifest"* && "$output" == *"chezmoi apply -P ~/.config/gemini/config/hooks.json"* ]] \
    || fail "the drift refusal must name both files and the parent-dirs fix: $output"

  # A swapped command inside an otherwise managed block drifts the same way.
  printf '%s\n' "$managed" | jq '.PreToolUse[0].hooks[0].command = "/usr/local/bin/other.sh"' | jq '{dcg: .}' >"$hooks"
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started agy with a swapped hook command: $output"

  # An equal .dcg block starts, and foreign top-level keys beside it are none of
  # the launcher's business.
  printf '%s\n' "$managed" | jq '{dcg: ., foreign: {keep: true}}' >"$hooks"
  launch_unsandboxed agy --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the launcher refused the managed hooks block: $output"
  [[ "$output" == *"agy argv"* ]] || fail "the launcher did not reach agy: $output"
}

@test "the codex guard blocks a destructive command and a protected patch and answers nothing on a benign call" {
  require_cmd node
  require_cmd dcg ai
  local guard="$REPO_ROOT/home/private_dot_config/exact_dcg/codex-guard.mjs"
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_codex-hook.sh"
  node --check "$guard"
  assert [ -f "$hook" ]

  # codex serializes tool_input.command for both guarded tools: Bash a string
  # array, apply_patch the freeform patch text. A block verdict rides on stdout
  # with exit 0, the agy shape, because the config's onFailure = "block" is the
  # other lever and neither may depend on the other.
  local destructive='{"tool_name":"Bash","tool_input":{"command":["rm","-rf","~"]},"cwd":"/tmp"}'
  local benign='{"tool_name":"Bash","tool_input":{"command":["ls","-la"]},"cwd":"/tmp"}'
  local patch='{"tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: /repo/.git/config\n@@\n-old\n+new\n*** End Patch"},"cwd":"/tmp"}'

  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$destructive" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a blocked command exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "the guard allowed a destructive command: $output"

  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$patch" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a blocked patch exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "the guard allowed a patch write to git's config: $output"

  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$benign" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a benign command exited $status (want 0): $output"
  [ "$(printf '%s' "$output" | jq -r '.decision // ""')" = "" ] \
    || fail "the guard answered a benign command with a verdict: $output"

  # Malformed input and a missing runtime both fail open upstream, so each must
  # come back as a block with exit 0.
  run bash -c 'printf "not-json" | "$1" "$2"' _ "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "malformed stdin exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "malformed stdin did not come back as a block: $output"

  local nobin="$BATS_TEST_TMPDIR/nobin" empty="$BATS_TEST_TMPDIR/empty-data"
  mkdir -p "$nobin" "$empty"
  run bash -c 'printf %s "$1" | env PATH="$2" XDG_DATA_HOME="$3" "$4" "$5"' _ "$benign" "$nobin" "$empty" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "missing node exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "a missing node did not come back as a block: $output"

  # A guard that crashes must still produce the verdict the wrapper prints itself.
  local fake="$BATS_TEST_TMPDIR/codex-hook"
  mkdir -p "$fake"
  cp "$hook" "$fake/codex-hook.sh"
  printf 'process.exit(1);\n' >"$fake/codex-guard.mjs"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$benign" "$BASH" "$fake/codex-hook.sh"
  [ "$status" -eq 0 ] || fail "a failing guard exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "a failing guard did not come back as a block: $output"
}

@test "the codex guard keeps each argv element a shell token so quoted words never block, while a quoted script still does" {
  require_cmd node
  require_cmd dcg ai
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_codex-hook.sh" payload
  # The dangerous words are one argv element (a commit message), not commands.
  payload="$(jq -cn '{tool_name:"Bash",tool_input:{command:["git","commit","-m",("docs: never run " + "rm -rf" + " ~ or git push " + "--force")]},cwd:"/tmp"}')"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$payload" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a quoted commit message exited $status (want 0): $output"
  [ "$(printf '%s' "$output" | jq -r '.decision // ""')" = "" ] \
    || fail "a quoted commit message was blocked: $output"

  payload="$(jq -cn '{tool_name:"Bash",tool_input:{command:["bash","-lc",("rm -rf" + " ~")]},cwd:"/tmp"}')"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$payload" "$BASH" "$hook"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "a destructive command inside bash -lc was allowed: $output"
}

@test "agent codex refuses to start unless config.toml runs the guard wrapper" {
  require_cmd node
  launcher_fixture
  local xdg="$BATS_TEST_TMPDIR/xdg"
  local cfg="$xdg/codex/config.toml"
  # The wrapper is stubbed to answer nothing: this test is the wiring check, and
  # the codex guard test above owns the verdicts.
  printf '// guard\n' >"$xdg/dcg/codex-guard.mjs"
  printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' >"$xdg/dcg/codex-hook.sh"
  printf '#!/bin/sh\nprintf "codex argv %%s\\n" "$*"\n' >"$BATS_TEST_TMPDIR/bin/codex"
  chmod +x "$xdg/dcg/codex-hook.sh" "$BATS_TEST_TMPDIR/bin/codex"
  git -C "$BATS_TEST_TMPDIR" init -q repo
  cd "$BATS_TEST_TMPDIR/repo"

  # codex reads hooks only from its config.toml, so a missing one starts it
  # unguarded.
  launch_unsandboxed codex --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started codex with no config.toml: $output"
  [[ "$output" == *"$cfg"* ]] || fail "the refusal must name the config file: $output"

  # A config.toml that does not run the wrapper leaves the guard unwired.
  mkdir -p "${cfg%/*}"
  printf '%s\n' 'sandbox_mode = "danger-full-access"' >"$cfg"
  launch_unsandboxed codex --no-sandbox -- hello
  [ "$status" -ne 0 ] || fail "the launcher started codex with no codex-hook.sh entry: $output"
  [[ "$output" == *"$cfg"* && "$output" == *"codex-hook.sh"* ]] \
    || fail "the refusal must name the config file and the entry: $output"

  # The managed shape carries the wrapper: this step passes.
  printf '%s\n' '[[hooks.PreToolUse]]' 'matcher = "Bash|apply_patch"' '[[hooks.PreToolUse.hooks]]' 'type = "command"' 'command = "\"$HOME/.config/dcg/codex-hook.sh\""' 'onFailure = "block"' >"$cfg"
  launch_unsandboxed codex --no-sandbox -- hello
  [ "$status" -eq 0 ] || fail "the launcher refused the managed hooks entry: $output"
  [[ "$output" == *"codex argv"* ]] || fail "the launcher did not reach codex: $output"
}

# bats test_tags=slow
@test "the codex guard checks a patch's Move to target and fails closed on unreadable payloads" {
  require_cmd node
  require_cmd dcg ai
  local guard="$REPO_ROOT/home/private_dot_config/exact_dcg/codex-guard.mjs"
  local hook="$REPO_ROOT/home/private_dot_config/exact_dcg/executable_codex-hook.sh"

  # A move's target is a write: it goes through the same write-axis floors as
  # an Update or Add header.
  local move_cfg move_hook
  move_cfg='{"tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: tmp.txt\n*** Move to: ~/.config/codex/config.toml\n*** End Patch"},"cwd":"/tmp"}'
  move_hook='{"tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: tmp.txt\n*** Move to: .git/hooks/pre-commit\n*** End Patch"},"cwd":"/tmp"}'
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$move_cfg" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "the move-to-config patch exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "the guard allowed a move onto codex's config.toml: $output"
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$move_hook" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "the move-to-hook patch exited $status (want 0): $output"
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
    || fail "the guard allowed a move onto git's hooks dir: $output"

  # Fail closed: an unreadable Bash payload never reaches dcg (which answers
  # allow for a non-string), and a tool_name the matcher should not have routed
  # here blocks instead of exiting 0 silently.
  local bad_command='{"tool_name":"Bash","tool_input":{"command":{"rm":"-rf ~"}},"cwd":"/tmp"}'
  local no_command='{"tool_name":"Bash","cwd":"/tmp"}'
  local unknown_tool='{"tool_name":"WebSearch","tool_input":{"query":"x"}}'
  local payload
  for payload in "$bad_command" "$no_command" "$unknown_tool"; do
    run bash -c 'printf %s "$1" | "$2" "$3"' _ "$payload" "$BASH" "$hook"
    [ "$status" -eq 0 ] || fail "an unreadable payload exited $status (want 0): $output"
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null \
      || fail "the guard allowed an unreadable payload ($payload): $output"
  done

  # The benign call still answers nothing.
  local benign='{"tool_name":"Bash","tool_input":{"command":["ls","-la"]},"cwd":"/tmp"}'
  run bash -c 'printf %s "$1" | "$2" "$3"' _ "$benign" "$BASH" "$hook"
  [ "$status" -eq 0 ] || fail "a benign command exited $status (want 0): $output"
  [ -z "$output" ] || fail "the guard answered a benign command: $output"
}
