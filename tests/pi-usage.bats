#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# Run the extension's /usage handler against a session dir and print the notice.
# The stub mirrors pi's real surface: pi.registerCommand(name, {handler}) and
# ctx.sessionManager.getSessionDir() / ctx.ui.notify(message, type).
run_usage() {
  local dir="$1"
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-usage/index.ts"
  run node --input-type=module -e '
    const dir = process.argv[1];
    const { default: leanUsage } = await import("'"$src"'");
    const commands = {};
    leanUsage({ registerCommand: (name, options) => { commands[name] = options; } });
    if (!commands.usage) { console.error("lean-usage registered no /usage command"); process.exit(1); }
    const notices = [];
    await commands.usage.handler("", {
      sessionManager: { getSessionDir: () => dir },
      ui: { notify: (message, type) => notices.push([type, message]) },
    });
    if (notices.length !== 1) { console.error(`want exactly 1 notice, got ${notices.length}`); process.exit(1); }
    if (notices[0][0] !== "info") { console.error(`want an "info" notice, got ${notices[0][0]}`); process.exit(1); }
    console.log(notices[0][1]);
  ' "$dir"
}

@test "pi lean-usage reports 7/30/90-day windows, top models and recent sessions from session jsonl" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-usage/index.ts"
  local dir="$BATS_TEST_TMPDIR/sessions"
  assert_file_exists "$src"
  mkdir -p "$dir"

  # Turn dates relative to now so the windows hold no matter when the suite runs:
  # 1h and 2h ago (A), 26h ago (B) and 20 days ago (C) — so 7d sees A+B only.
  local stamps h1 h2 y1 d20
  stamps="$(node -e 'const n=Date.now();for(const h of [1,2,26,480])console.log(new Date(n-h*3600e3).toISOString())')"
  { read -r h1 && read -r h2 && read -r y1 && read -r d20; } <<<"$stamps"

  # A: two turns plus a truncated line that must be skipped, not thrown on, and
  # not counted (the 7d row reading 4 turns is what proves it).
  cat >"$dir/2026-01-01T00-00-00-000Z_aaaaaaaa-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"session","id":"r","timestamp":"$h1"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":1000,"cacheRead":2000,"cacheWrite":0,"output":100,"reasoning":0,"totalTokens":3100,"cost":{"total":0.5}}},"timestamp":"$h1"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":500,"cacheRead":1000,"cacheWrite":0,"output":50,"reasoning":0,"totalTokens":1550,"cost":{"total":0.25}}},"timestamp":"$h2"}
{"type":"message","message":{"role":"assistant","usage":{"input":9
EOF

  # B: a turn with no cost object at all, a usage-null user message, and a
  # non-message entry type.
  cat >"$dir/2026-01-01T00-00-00-000Z_bbbbbbbb-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"session_info","timestamp":"$y1"}
{"type":"message","message":{"role":"user","usage":null},"timestamp":"$y1"}
{"type":"message","message":{"role":"assistant","model":"prov/beta","usage":{"input":400,"cacheRead":0,"cacheWrite":0,"output":60,"reasoning":0,"totalTokens":460,"cost":{"total":0.2}}},"timestamp":"$y1"}
{"type":"message","message":{"role":"assistant","model":"prov/beta","usage":{"input":200,"cacheRead":100,"cacheWrite":0,"output":40,"totalTokens":340}},"timestamp":"$y1"}
EOF

  # C: 20 days back, so 30d and 90d see it and 7d must not.
  cat >"$dir/2026-01-01T00-00-00-000Z_cccccccc-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"model_change","timestamp":"$d20"}
{"type":"message","message":{"role":"assistant","usage":{"input":100,"cacheRead":100,"cacheWrite":0,"output":100,"reasoning":0,"totalTokens":200,"cost":{"total":1}}},"timestamp":"$d20"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":2000,"cacheRead":3000,"cacheWrite":0,"output":350,"reasoning":0,"totalTokens":5350,"cost":{"total":1}}},"timestamp":"$d20"}
EOF

  run_usage "$dir"
  [ "$status" -eq 0 ] || fail "pi lean-usage /usage failed: $output"

  # 4 turns / 2 sessions / $0.75+$0.20 for 7d; C only joins from 30d ($2.95).
  printf '%s\n' "$output" | grep -Eq '^7d[[:space:]]+4[[:space:]]+2[[:space:]]+.*\$0\.95$' || fail "7d row wrong:
$output"
  printf '%s\n' "$output" | grep -Eq '^30d[[:space:]]+6[[:space:]]+3[[:space:]]+.*\$2\.95$' || fail "30d row wrong:
$output"
  printf '%s\n' "$output" | grep -Eq '^90d[[:space:]]+6[[:space:]]+3[[:space:]]+.*\$2\.95$' || fail "90d row wrong:
$output"

  # 30-day model table: alpha-model leads with 3100+1550+5350 tokens, and the
  # turn that names no model is still accounted for under "unknown".
  printf '%s\n' "$output" | grep -q '^top models (30d by tokens)$' || fail "no model table:
$output"
  printf '%s\n' "$output" | grep -Eq '^prov/alpha-model[[:space:]]+10k$' || fail "model totals wrong:
$output"
  printf '%s\n' "$output" | grep -Eq '^unknown[[:space:]]+200$' || fail "model-less turn not accounted for:
$output"
  printf '%s\n' "$output" | grep -Eq '^prov/beta[[:space:]]+800$' || fail "missing-cost turn dropped:
$output"

  # One recent-session row per file, newest first, so A (1h) leads C (20d).
  local rows
  rows="$(printf '%s\n' "$output" | grep -Ec '^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[a-f]{8}-[0-9]{4}')"
  [ "$rows" = "3" ] || fail "want 3 recent-session rows, got $rows:
$output"
  printf '%s\n' "$output" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+aaaaaaaa-0000[[:space:]]+prov/alpha-model' || fail "newest session row wrong:
$output"
  printf '%s\n' "$output" | grep -Eq 'cccccccc-0000[[:space:]]+prov/alpha-model' || fail "model-less session row wrong:
$output"

  # 20-day-old turns must date their own row, not the file's mtime.
  local want
  want="$(node -e 'console.log(new Date(Date.now()-480*3600e3).toISOString().slice(0,10))')"
  printf '%s\n' "$output" | grep -Eq "^$want[[:space:]]+cccccccc-0000" || fail "stale session dated wrong (want $want):
$output"
}

@test "pi lean-usage prints no usage data instead of failing on an empty session dir" {
  require_cmd node
  local dir="$BATS_TEST_TMPDIR/empty"
  mkdir -p "$dir"

  run_usage "$dir"
  [ "$status" -eq 0 ] || fail "pi lean-usage failed on an empty dir: $output"
  printf '%s\n' "$output" | grep -q 'no usage data' || fail "empty dir did not report no usage data:
$output"

  # A session dir that does not exist at all is the same non-event.
  run_usage "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 0 ] || fail "pi lean-usage failed on a missing dir: $output"
  printf '%s\n' "$output" | grep -q 'no usage data' || fail "missing dir did not report no usage data:
$output"
}

# A child run's transcript is a whole session file of its own, so it needs its own
# parent directory named after the parent session file.
child_turn() {
  local dir="$1" parent="$2" agent="$3" tokens="$4" at="$5"
  local path="$dir/$parent/r-1/run-0"
  mkdir -p "$path"
  printf '%s\n' "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"prov/$agent\",\"usage\":{\"input\":$((tokens - 100)),\"cacheRead\":0,\"cacheWrite\":0,\"output\":100,\"reasoning\":0,\"totalTokens\":$tokens,\"cost\":{\"total\":0.25}}},\"timestamp\":\"$at\"}" >"$path/session.jsonl"
}

@test "pi lean-usage folds subagent child sessions and non-message usage into the parent row" {
  require_cmd node
  local dir="$BATS_TEST_TMPDIR/children"
  local parent="2026-01-01T00-00-00-000Z_dddddddd-0000-0000-0000-000000000000"
  mkdir -p "$dir"

  local stamps h1 h2 d29
  stamps="$(node -e 'const n=Date.now();for(const h of [1,2,696])console.log(new Date(n-h*3600e3).toISOString())')"
  { read -r h1 && read -r h2 && read -r d29; } <<<"$stamps"

  # One recent turn, both rollups pi writes on the parent side for one child (the
  # subagent result and the background wait that returns it — the child files
  # already account for both), and a compaction whose usage sits on the entry
  # rather than on a message — 29 days back, so only 30d and 90d see it.
  cat >"$dir/$parent.jsonl" <<EOF
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":1000,"cacheRead":0,"cacheWrite":0,"output":100,"reasoning":0,"totalTokens":1100,"cost":{"total":0.5}}},"timestamp":"$h1"}
{"type":"message","message":{"role":"toolResult","toolName":"subagent","usage":{"input":9000,"cacheRead":0,"cacheWrite":0,"output":999,"totalTokens":9999,"cost":{"total":9}}},"timestamp":"$h1"}
{"type":"message","message":{"role":"toolResult","toolName":"bg_wait","usage":{"input":9000,"cacheRead":0,"cacheWrite":0,"output":999,"totalTokens":9999,"cost":{"total":9}}},"timestamp":"$h2"}
{"type":"compaction","model":"prov/compact-model","usage":{"input":700,"cacheRead":0,"cacheWrite":0,"output":300,"reasoning":0,"totalTokens":1000,"cost":{"total":0.3}},"timestamp":"$d29"}
EOF
  child_turn "$dir" "$parent" child-model 5000 "$h2"

  run_usage "$dir"
  [ "$status" -eq 0 ] || fail "pi lean-usage failed on child sessions: $output"

  # 7d: the parent's turn plus the child's, one session, 1100 + 5000 tokens and
  # $0.50 + $0.25. Either 9999-token rollup appearing anywhere would read as 6.1k+.
  printf '%s\n' "$output" | grep -Eq '^7d[[:space:]]+2[[:space:]]+1[[:space:]]+5\.9k[[:space:]]+.*6\.1k[[:space:]]+\$0\.75$' || fail "7d row does not include the child: $output"
  printf '%s\n' "$output" | grep -Eq '^30d[[:space:]]+3[[:space:]]+1[[:space:]]+.*7\.1k[[:space:]]+\$1\.05$' || fail "compaction usage not counted: $output"
  printf '%s\n' "$output" | grep -Eq '^90d[[:space:]]+3[[:space:]]+1[[:space:]]+.*7\.1k[[:space:]]+\$1\.05$' || fail "90d row wrong: $output"

  # The child's model leads the 30-day table, and the compaction's own model is
  # accounted for under its entry-level model field.
  printf '%s\n' "$output" | grep -Eq '^prov/child-model[[:space:]]+5\.0k$' || fail "child model missing from the model table: $output"
  printf '%s\n' "$output" | grep -Eq '^prov/compact-model[[:space:]]+1\.0k$' || fail "compaction model missing: $output"

  # One recent-session row: the child is the parent's spend, not a session.
  local rows
  rows="$(printf '%s\n' "$output" | grep -Ec '^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[a-f0-9]{8}-')"
  [ "$rows" = "1" ] || fail "want 1 recent-session row, got $rows: $output"
  printf '%s\n' "$output" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+dddddddd-0000.*7\.1k[[:space:]]+\$1\.05$' || fail "parent row does not carry the child's spend: $output"
}

@test "pi lean-usage prints an empty model table instead of throwing when only the 90-day window has turns" {
  require_cmd node
  local dir="$BATS_TEST_TMPDIR/old"
  mkdir -p "$dir"

  local at
  at="$(node -e 'console.log(new Date(Date.now()-45*86400e3).toISOString())')"
  printf '%s\n' "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"prov/old-model\",\"usage\":{\"input\":400,\"cacheRead\":0,\"cacheWrite\":0,\"output\":100,\"reasoning\":0,\"totalTokens\":500,\"cost\":{\"total\":0.1}}},\"timestamp\":\"$at\"}" >"$dir/2026-01-01T00-00-00-000Z_eeeeeeee-0000-0000-0000-000000000000.jsonl"

  run_usage "$dir"
  [ "$status" -eq 0 ] || fail "pi lean-usage threw on an empty 30-day window: $output"
  printf '%s\n' "$output" | grep -Eq '^30d[[:space:]]+0[[:space:]]+0' || fail "30d row is not empty: $output"
  printf '%s\n' "$output" | grep -Eq '^90d[[:space:]]+1[[:space:]]+1' || fail "90d row missed the turn: $output"
  [ "$(printf '%s\n' "$output" | grep -A1 '^top models (30d by tokens)$' | tail -1)" = "(none)" ] || fail "empty model table not reported as (none): $output"
}

@test "pi lean-usage is managed in pi's auto-discovered extensions dir" {
  require_cmd chezmoi
  toolchain_enabled pi || skip "pi toolchain disabled"
  # extensions/* ignores the whole dir, so the extension is only applied because
  # .chezmoiignore re-includes it by name.
  chezmoi --source "$REPO_ROOT" managed --exclude=externals | grep -Fxq '.config/pi/agent/extensions/lean-usage/index.ts' \
    || fail "pi lean-usage path not managed"
}
