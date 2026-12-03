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

# Print the rows of one window's section.
section() {
  printf '%s\n' "$output" | awk -v want="last $1 days" '$0 == want { on = 1; next } /^last [0-9]+ days$/ { on = 0 } on'
}

@test "pi lean-usage reports per-model token and cost totals for the last 7 and 30 days" {
  require_cmd node
  local dir="$BATS_TEST_TMPDIR/sessions"
  mkdir -p "$dir"

  # Turn dates relative to now so the windows hold no matter when the suite runs:
  # 1h and 2h ago, 26h ago (all inside 7 days), 20 days ago (only 30 days), and
  # 45 days ago (neither).
  local stamps h1 h2 y1 d20 d45
  stamps="$(node -e 'const n=Date.now();for(const h of [1,2,26,480,1080])console.log(new Date(n-h*3600e3).toISOString())')"
  { read -r h1 && read -r h2 && read -r y1 && read -r d20 && read -r d45; } <<<"$stamps"

  # Two turns of one model, plus a truncated line that must be skipped, not
  # thrown on, and not counted.
  cat >"$dir/2026-01-01T00-00-00-000Z_aaaaaaaa-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"session","id":"r","timestamp":"$h1"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":1000,"cacheRead":2000,"cacheWrite":0,"output":100,"reasoning":0,"totalTokens":3100,"cost":{"total":0.5}}},"timestamp":"$h1"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":500,"cacheRead":1000,"cacheWrite":0,"output":50,"reasoning":0,"totalTokens":1550,"cost":{"total":0.25}}},"timestamp":"$h2"}
{"type":"message","message":{"role":"assistant","usage":{"input":9
EOF

  # A turn with no cost object, a usage-null user message and a non-message entry.
  cat >"$dir/2026-01-01T00-00-00-000Z_bbbbbbbb-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"session_info","timestamp":"$y1"}
{"type":"message","message":{"role":"user","usage":null},"timestamp":"$y1"}
{"type":"message","message":{"role":"assistant","model":"prov/beta","usage":{"input":400,"cacheRead":0,"cacheWrite":0,"output":60,"reasoning":0,"totalTokens":460}},"timestamp":"$y1"}
EOF

  # 20 days back: only the 30-day window sees it.
  cat >"$dir/2026-01-01T00-00-00-000Z_cccccccc-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"model_change","timestamp":"$d20"}
{"type":"message","message":{"role":"assistant","model":"prov/alpha-model","usage":{"input":2000,"cacheRead":3000,"cacheWrite":0,"output":350,"reasoning":0,"totalTokens":5350,"cost":{"total":1}}},"timestamp":"$d20"}
EOF

  # 45 days back: reported by neither window.
  cat >"$dir/2026-01-01T00-00-00-000Z_dddddddd-0000-0000-0000-000000000000.jsonl" <<EOF
{"type":"message","message":{"role":"assistant","model":"prov/stale-model","usage":{"input":400,"cacheRead":0,"cacheWrite":0,"output":100,"reasoning":0,"totalTokens":500,"cost":{"total":0.1}}},"timestamp":"$d45"}
EOF

  run_usage "$dir"
  [ "$status" -eq 0 ] || fail "pi lean-usage /usage failed: $output"

  # 7 days: alpha 3100 + 1550, beta 460, and nothing from the 20- or 45-day files.
  section 7 | grep -Eq '^prov/alpha-model[[:space:]]+4\.7k[[:space:]]+\$0\.75$' || fail "7d alpha total wrong: $(section 7)"
  section 7 | grep -Eq '^prov/beta[[:space:]]+460[[:space:]]+\$0\.00$' || fail "7d beta total wrong: $(section 7)"
  section 7 | grep -q 'prov/stale-model' && fail "7d counted a 45-day-old session: $(section 7)"

  # 30 days: the 20-day-old turn joins alpha, the 45-day-old one still does not.
  section 30 | grep -Eq '^prov/alpha-model[[:space:]]+10k[[:space:]]+\$1\.75$' || fail "30d alpha total wrong: $(section 30)"
  section 30 | grep -q 'prov/stale-model' && fail "30d counted a 45-day-old session: $(section 30)"

  # A session dir that does not exist is a non-event, not a failure.
  run_usage "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 0 ] || fail "pi lean-usage failed on a missing dir: $output"
  printf '%s\n' "$output" | grep -q 'no usage data' || fail "missing dir did not report no usage data:
$output"
}
