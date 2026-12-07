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

# The footer imports @earendil-works/pi-tui, which only pi's own runtime aliases, so
# run a copy of the extension beside a one-export stub of that package. Prints the
# copy's own directory.
footer_sandbox() {
  local dir="$BATS_TEST_TMPDIR/footer"
  mkdir -p "$dir/node_modules/@earendil-works/pi-tui" "$dir/ext"
  printf '%s\n' '{"name":"@earendil-works/pi-tui","version":"0.0.0","type":"module","main":"index.js"}' \
    >"$dir/node_modules/@earendil-works/pi-tui/package.json"
  printf '%s\n' 'export const visibleWidth = (text) => [...text].length;' \
    >"$dir/node_modules/@earendil-works/pi-tui/index.js"
  cp "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-footer/index.ts" "$dir/ext/index.ts"
  printf '%s\n' "$dir/ext/index.ts"
}

# Drive the footer through a session start and one /preset switch and print the row
# each state renders, one per line. Any extra arguments go to env before node, so a
# test can set or unset AGENT_SANDBOX.
run_footer() {
  local file="$1"
  shift
  local program="$BATS_TEST_TMPDIR/footer.mjs"
  cat >"$program" <<'JS'
const leanFooter = (await import(process.argv[2])).default;
const handlers = new Map();
const on = (event, handler) => handlers.set(event, [...(handlers.get(event) ?? []), handler]);
const emit = async (event, arg) => {
  for (const handler of handlers.get(event) ?? []) await handler({ type: event }, arg);
};
// pi's surface as the footer uses it: the event hook, the thinking level, the footer
// factory its session context registers, and the session ledger it reads back.
leanFooter({ on, getThinkingLevel: () => "medium" });
let footer = null;
const entries = [];
const sessionCtx = (preset) => {
  entries.push({ type: "custom", customType: "lean-preset", data: { name: preset } });
  return {
    hasUI: true,
    thinkingLevel: "medium",
    model: { id: "prov/model", contextWindow: 200000 },
    sessionManager: { getEntries: () => entries, getCwd: () => "/tmp/work" },
    getContextUsage: () => ({ tokens: 12000, contextWindow: 200000, percent: 6 }),
    ui: { setFooter: (factory) => { footer = factory; } },
  };
};
await emit("session_start", sessionCtx("home-ai"));
const row = footer({ requestRender() {} }, { fg: (_token, text) => text }, { getGitBranch: () => "main", onBranchChange: () => () => {} });
console.log(row.render(200).join(" | "));
await emit("model_select", sessionCtx("opencode-go"));
console.log(row.render(200).join(" | "));
JS
  run env "$@" node "$program" "$file"
}

# Print the rows of one window's section.
section() {
  printf '%s\n' "$output" | awk -v want="last $1 days" '$0 == want { on = 1; next } /^last [0-9]+ days$/ { on = 0 } on'
}

# bats test_tags=slow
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

@test "pi lean-footer marks a session outside the sandbox and drops the mark inside it" {
  require_cmd node
  local file
  file="$(footer_sandbox)"

  run_footer "$file" -u AGENT_SANDBOX
  [ "$status" -eq 0 ] || fail "pi lean-footer render failed: $output"
  [[ "$output" == *"⚠"* ]] || fail "unset AGENT_SANDBOX did not show the caution segment:
$output"

  run_footer "$file" AGENT_SANDBOX=1
  [ "$status" -eq 0 ] || fail "pi lean-footer render failed under AGENT_SANDBOX=1: $output"
  [[ "$output" != *"⚠"* ]] || fail "AGENT_SANDBOX=1 still showed the caution segment:
$output"
}

# bats test_tags=slow
@test "pi lean-footer shows the branch, the context in use and the preset a switch landed on" {
  require_cmd node
  local file first second
  file="$(footer_sandbox)"

  run_footer "$file" -u AGENT_SANDBOX
  [ "$status" -eq 0 ] || fail "pi lean-footer render failed: $output"
  first="$(printf '%s\n' "$output" | sed -n 1p)"
  second="$(printf '%s\n' "$output" | sed -n 2p)"

  [[ "$first" == *"⎇ main"* ]] || fail "the row did not show the git branch: $first"
  [[ "$first" == *"ctx 12k/200k (6%)"* ]] || fail "the row did not show context usage: $first"
  [[ "$first" == *"home-ai"* ]] || fail "the row did not show the persisted preset: $first"
  [[ "$second" == *"opencode-go"* ]] || fail "the row did not follow the /preset switch: $second"
  [[ "$second" != *"home-ai"* ]] || fail "the row kept the previous preset after a switch: $second"
}
