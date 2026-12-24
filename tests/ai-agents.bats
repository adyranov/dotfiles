#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The shared agent stack: AGENTS.md and skills symlinks, shared role briefs, MCP wiring, and pi's rendered role extensions.

@test "shared AGENTS.md and skills symlinks resolve for all enabled agents" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  assert [ -f "$HOME/.config/agents/AGENTS.md" ]
  assert_symlink_resolves "$HOME/.agents" "$HOME/.config/agents"

  # pi and codex first: the claude block below may skip the test when its
  # sandbox denial fires, and skip ends the test at once.
  if toolchain_enabled pi; then
    assert_symlink_resolves "$HOME/.config/pi/agent/AGENTS.md" "$HOME/.config/agents/AGENTS.md"
  fi
  if toolchain_enabled codex; then
    assert_symlink_resolves "$HOME/.config/codex/AGENTS.md" "$HOME/.config/agents/AGENTS.md"
  fi
  if toolchain_enabled claude; then
    # The pi sandbox denies reading $HOME/.config/claude itself, so a stat on
    # any path inside it cannot tell a denial from a missing file: probe the
    # denied root and skip with a reason naming the denial when unreadable.
    # Only the agent sandbox justifies the skip (the launcher exports
    # AGENT_SANDBOX); on an unsandboxed host an unreadable path is a real
    # broken config and must fail.
    if ! ls "$HOME/.config/claude" >/dev/null 2>&1; then
      [ -n "${AGENT_SANDBOX:-}" ] || fail "claude config dir unreadable outside the agent sandbox"
      skip "claude config dir unreadable (agent sandbox denies the read)"
    fi
    assert_symlink_resolves "$HOME/.config/claude/CLAUDE.md" "$HOME/.config/agents/AGENTS.md"
    assert_symlink_resolves "$HOME/.config/claude/skills" "$HOME/.config/agents/skills"
    # The plugins target sits outside ~/.config, where an agent sandbox may deny
    # the read; a stat the sandbox answers EPERM looks exactly like a missing
    # file, so skip with a reason rather than fail on the denial, and only
    # under the agent sandbox (AGENT_SANDBOX, exported by the launcher).
    if [ ! -e "$HOME/.local/share/claude/plugins" ]; then
      [ -n "${AGENT_SANDBOX:-}" ] || fail "claude plugins target missing outside the agent sandbox"
      skip "claude plugins target not observable (agent sandbox denies the read)"
    fi
    assert_symlink_resolves "$HOME/.config/claude/plugins" "$HOME/.local/share/claude/plugins"
  fi
}

# bats test_tags=slow
@test "every rendered pi role extension resolves in the installed npm tree" {
  # Absolute entries are the whole isolation story, so they must resolve here.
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

# bats test_tags=slow
@test "the shared role brief is the one body every harness renders under its frontmatter" {
  local out="$BATS_TEST_TMPDIR/rolebrief" role
  mkdir -p "$out"
  # The roster comes from the shared data, never a list repeated here.
  local roles accounts data
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  [ -n "$roles" ] || fail "roles.toml carries no roles"
  accounts="$(python3 -c '
import json, sys, tomllib
print(json.dumps(tomllib.load(open(sys.argv[1], "rb"))["ai"]["account_order"]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  data="{\"host\":{\"ai_accounts\":$accounts},\"toolchains\":{\"claude\":true,\"pi\":true,\"agy\":true}}"

  for role in $roles; do
    local shared="$out/shared-$role.md"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_roles/${role}.md.tmpl" "$shared" "$data" \
      || fail "the shared brief $role failed to render"
    # pi has no orchestrator file: the main session is the orchestrator.
    local harness dir tmpl rendered compared=0
    for harness in claude pi; do
      case "$harness" in
        claude) dir="$REPO_ROOT/home/private_dot_config/private_claude/exact_agents" ;;
        pi) dir="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" ;;
      esac
      tmpl="$dir/${role}.md.tmpl"
      [ -f "$tmpl" ] || continue
      rendered="$out/$harness-$role.md"
      render_with_data "$tmpl" "$rendered" "$data" \
        || fail "the $harness agent $role failed to render"
      python3 - "$shared" "$rendered" <<'PY' || fail "the $harness $role body drifted from the shared brief"
import pathlib, sys
shared = pathlib.Path(sys.argv[1]).read_bytes()
lines = pathlib.Path(sys.argv[2]).read_text().splitlines(keepends=True)
if not lines or lines[0] != "---\n":
    sys.exit("no frontmatter")
end = next(i for i in range(1, len(lines)) if lines[i] == "---\n")
body = "".join(lines[end + 1:])
if not body.startswith("\n"):
    sys.exit("no blank line between frontmatter and body")
if body[1:].encode() != shared:
    sys.exit("body differs")
PY
      compared=$((compared + 1))
    done
    [ "$compared" -gt 0 ] || fail "no harness renders the $role brief"
  done
}

@test "every harness wires the exa MCP server and its researcher, with no key in any rendered file" {
  local out="$BATS_TEST_TMPDIR/exa" accounts data
  mkdir -p "$out"

  # claude wires the catalog entry into .claude.json's mcpServers.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/private_claude/modify_private_dot_claude.json" "" "$out/claude.json" \
    || fail "claude's .claude.json failed to render"
  jq -e '.mcpServers.exa == {args: [], command: "exa-mcp-server", type: "stdio"}' "$out/claude.json" >/dev/null \
    || fail "claude did not wire the exa MCP server: $(jq -c .mcpServers "$out/claude.json")"

  # agy reads ~/.gemini/config/mcp_config.json and writes it itself (agy mcp add,
  # the /mcp toggles), so a file that already complies passes through unchanged.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "" "$out/agy.json" \
    || fail "agy's mcp_config.json failed to render"
  jq -e '.mcpServers.exa == {args: [], command: "exa-mcp-server"}' "$out/agy.json" >/dev/null \
    || fail "agy did not wire the exa MCP server: $(jq -c .mcpServers "$out/agy.json")"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "$(cat "$out/agy.json")" "$out/agy-again.json" \
    || fail "a compliant agy mcp_config.json failed to re-render"
  # Command substitution strips the trailing newline, so compare the content.
  [ "$(cat "$out/agy-again.json")" = "$(cat "$out/agy.json")" ] \
    || fail "a compliant agy mcp_config.json was rewritten"

  # codex registers it as a stdio [mcp_servers.exa] table in its config.toml.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" "" "$out/codex.toml" \
    || fail "codex's config.toml failed to render"
  grep -A2 '\[mcp_servers\.exa\]' "$out/codex.toml" | grep -q 'command = "exa-mcp-server"' \
    || fail "codex did not wire the exa MCP server: $(cat "$out/codex.toml")"

  # The researcher grants Exa in the claude frontmatter; agy's researcher reaches
  # it through the global mcp_config.json wired above, and pi's through
  # pi-web-access, which already reads the EXA_API_KEY phantom.
  accounts="$(python3 -c '
import json, sys, tomllib
print(json.dumps(tomllib.load(open(sys.argv[1],"rb"))["ai"]["account_order"]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  data="{\"host\":{\"ai_accounts\":$accounts},\"toolchains\":{\"claude\":true,\"pi\":true,\"agy\":true}}"
  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/exact_agents/researcher.md.tmpl" "$out/claude-researcher.md" "$data" \
    || fail "the claude researcher failed to render"
  grep -q -- '^  - mcp__exa__\*$' "$out/claude-researcher.md" \
    || fail "the claude researcher grants no Exa tools: $(sed -n '1,20p' "$out/claude-researcher.md")"

  # The shared brief routes the fetch through Exa.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_roles/researcher.md.tmpl" "$out/shared-researcher.md" "$data" \
    || fail "the shared researcher brief failed to render"
  grep -qi 'through Exa' "$out/shared-researcher.md" \
    || fail "the researcher brief does not fetch through Exa"

  # No rendered artifact holds a key-shaped string: the key reaches an agent
  # only as the nono phantom, never as a value in a file.
  if grep -rEl 'exa-[A-Za-z0-9]{16,}' "$out"; then
    fail "a rendered file carries a key-shaped Exa string"
  fi
}

@test "the agy mcp modify template adds exa to an mcp_config.json that already carries another server" {
  local out="$BATS_TEST_TMPDIR/agy-mcp-merge"
  mkdir -p "$out"
  printf '%s\n' '{"mcpServers":{"other":{"command":"other-server"}}}' >"$out/existing.json"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "$(cat "$out/existing.json")" "$out/merged.json" \
    || fail "an agy mcp_config.json carrying another server failed to render"
  jq -e '.mcpServers.exa == {args: [], command: "exa-mcp-server"}
    and .mcpServers.other == {command: "other-server"}' "$out/merged.json" >/dev/null \
    || fail "the merge dropped an existing server or failed to add exa: $(jq -c .mcpServers "$out/merged.json")"
}

@test "the agy mcp modify template passes a compliant mcp_config.json through byte-identical" {
  local out="$BATS_TEST_TMPDIR/agy-mcp-compliant"
  mkdir -p "$out"
  # The managed exa and engram entries the template writes, without a trailing
  # newline: render_modify_with_stdin strips one from the input, so the
  # comparison below holds on the bytes the template actually sees.
  printf '%s' '{"mcpServers":{"exa":{"args":[],"command":"exa-mcp-server"},"engram":{"args":["mcp","--tools=agent"],"command":"engram"}}}' >"$out/compliant.json"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "$(cat "$out/compliant.json")" "$out/again.json" \
    || fail "a compliant agy mcp_config.json failed to re-render"
  [[ "$(cat "$out/compliant.json"; printf x)" == "$(cat "$out/again.json"; printf x)" ]] \
    || fail "a compliant agy mcp_config.json was rewritten"
}
