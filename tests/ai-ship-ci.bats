#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The CI watcher of ship v3: ship-ci polls `gh pr checks` deterministically
# and emits one structured JSON line per outcome. A stub `gh` on PATH answers
# from fixture files, so every path — pass, fail with log extraction, timeout
# and the ledger recording — runs without a network or a real repository.

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_CI="$SHIP_DIR/exact_scripts/executable_ship-ci"

# Write a fixture file without a redirect onto a variable path.
ci_write() { printf '%s\n' "$2" | tee "$1" >/dev/null; }

# The gh stub: every argv lands in $CI_STUB_LOG, and each call answers from
# the fixture the matching CI_STUB_* variable names.
ci_stub_bin() {
  local stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  tee "$stub/gh" <<'STUB' >/dev/null
#!/bin/sh
printf 'gh %s\n' "$*" >>"$CI_STUB_LOG"
case "$1:$2" in
pr:view) printf '{"headRefOid":"%s"}\n' "${CI_STUB_SHA:-deadbeef}" ;;
pr:checks) cat "${CI_STUB_CHECKS:?}" ;;
run:list) cat "${CI_STUB_RUNS:-/dev/null}" ;;
run:view) cat "${CI_STUB_LOGS:-/dev/null}" ;;
esac
exit 0
STUB
  chmod +x "$stub/gh"
}

# Run ship-ci against the stub with the fixtures the caller exported.
ship_ci() {
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" CI_STUB_LOG="$BATS_TEST_TMPDIR/gh.log" \
    "$SHIP_CI" "$@"
}

ci_log_has() { grep -qF -e "$1" "$BATS_TEST_TMPDIR/gh.log" 2>/dev/null; }

@test "ship-ci reports all-green checks as one pass JSON with the head sha" {
  ci_stub_bin
  export CI_STUB_CHECKS="$BATS_TEST_TMPDIR/checks.json"
  ci_write "$CI_STUB_CHECKS" '[
    {"name":"lint","bucket":"pass","link":"https://example.invalid/1","workflow":"CI"},
    {"name":"docs","bucket":"skipping","link":"https://example.invalid/2","workflow":"CI"}]'

  ship_ci --pr 7 --interval 1 --timeout 5
  [ "$status" -eq 0 ] || fail "the watch failed over green checks: $output"
  jq -e '.status == "pass" and .pr == "7" and .sha == "deadbeef" and
    (.checks | length == 2) and ([.checks[].bucket] | all(IN("pass", "skipping")))' \
    <<<"$output" >/dev/null || fail "the pass JSON is not the agreed shape: $output"
}

@test "ship-ci fails on a failing check and extracts a bounded log excerpt" {
  ci_stub_bin
  export CI_STUB_CHECKS="$BATS_TEST_TMPDIR/checks.json" \
    CI_STUB_RUNS="$BATS_TEST_TMPDIR/runs.json" CI_STUB_LOGS="$BATS_TEST_TMPDIR/logs.txt"
  ci_write "$CI_STUB_CHECKS" '[
    {"name":"lint","bucket":"pass","link":"https://example.invalid/1","workflow":"CI"},
    {"name":"test","bucket":"fail","link":"https://example.invalid/2","workflow":"CI"}]'
  ci_write "$CI_STUB_RUNS" '[
    {"databaseId":42,"displayTitle":"test","conclusion":"failure"},
    {"databaseId":41,"displayTitle":"lint","conclusion":"success"}]'
  # A wall of log text: only the bounded tail may reach the repair worker.
  {
    local_i=1
    while [ "$local_i" -le 300 ]; do
      printf 'noise line %s\n' "$local_i"
      local_i=$((local_i + 1))
    done
    printf 'error: the test suite blew up\n'
  } >"$CI_STUB_LOGS"

  ship_ci --pr 7 --interval 1 --timeout 5
  [ "$status" -eq 1 ] || fail "the watch exited 0 over a failing check: $output"
  jq -e '.status == "fail" and .pr == "7" and .sha == "deadbeef" and
    (.failed | length == 1) and .failed[0].run == 42 and
    .failed[0].conclusion == "failure"' <<<"$output" >/dev/null ||
    fail "the fail JSON does not name the failed run: $output"
  log=$(jq -r '.failed[0].log' <<<"$output")
  grep -q 'the test suite blew up' <<<"$log" ||
    fail "the excerpt does not carry the failure: $log"
  [ "$(printf '%s\n' "$log" | wc -l | tr -d ' ')" -le 80 ] ||
    fail "the excerpt is unbounded: $(printf '%s\n' "$log" | wc -l) lines"
  ci_log_has "run view 42 --log-failed" ||
    fail "the failed run's log was never fetched: $(cat "$BATS_TEST_TMPDIR/gh.log")"
}

@test "ship-ci times out on a pending check once the clock budget is spent" {
  ci_stub_bin
  export CI_STUB_CHECKS="$BATS_TEST_TMPDIR/checks.json"
  ci_write "$CI_STUB_CHECKS" '[
    {"name":"lint","bucket":"pending","link":"https://example.invalid/1","workflow":"CI"}]'

  # One poll at a one-second budget: the deadline expires without a sleep.
  ship_ci --pr 7 --interval 1 --timeout 1
  [ "$status" -eq 3 ] || fail "the watch did not exit on the timeout code: $status $output"
  jq -e '.status == "timeout" and .pr == "7" and .sha == "deadbeef" and
    .pending == ["lint"]' <<<"$output" >/dev/null ||
    fail "the timeout JSON does not name the pending checks: $output"
}

# A repo whose issues dir feeds `ship-state init`; prints the repo path and
# writes the preflight JSON beside it.
ci_ledger_repo() {
  local repo="$BATS_TEST_TMPDIR/cirepo"
  mkdir -p "$repo/issues"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ci_write "$repo/AGENTS.md" '# Repo

Gate: mise run check'
  ci_write "$repo/issues/01-a.md" '# 01: A

Blocked by: None (can start immediately)

- [ ] one'
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  jq -n --arg root "$repo" \
    '{feature: "my-feature", root: $root, spec: ($root + "/spec.md"),
      tickets_glob: ($root + "/issues/*.md"), base: "main",
      gate: "mise run check", branch: "feat/my-feature", tickets: ["01"]}' \
    >"$BATS_TEST_TMPDIR/preflight.json"
  printf '%s\n' "$repo"
}

@test "ship-ci records a fail and a timeout in the Run Ledger with --run-id" {
  ci_stub_bin
  export CI_STUB_CHECKS="$BATS_TEST_TMPDIR/checks.json" \
    CI_STUB_RUNS="$BATS_TEST_TMPDIR/runs.json"
  ci_write "$CI_STUB_CHECKS" '[
    {"name":"test","bucket":"fail","link":"https://example.invalid/2","workflow":"CI"}]'
  ci_write "$CI_STUB_RUNS" '[]'

  local repo ledger
  repo="$(ci_ledger_repo)"
  cd "$repo"
  "$SHIP_DIR/exact_scripts/executable_ship-state" init r1 \
    --preflight "$BATS_TEST_TMPDIR/preflight.json" >/dev/null
  ledger="$(git -C "$repo" rev-parse --absolute-git-dir)/ship-runs/r1.json"

  ship_ci --pr 7 --run-id r1 --interval 1 --timeout 5
  [ "$status" -eq 1 ] || fail "the watch exited 0 over a failing check: $output"
  jq -e '.stages.ci.status == "fail" and .stages.ci.failed[0].name == "test"' "$ledger" \
    >/dev/null || fail "the fail was not recorded in the ledger: $(jq -c .stages "$ledger")"

  # A timeout lands in the ledger the same way.
  ci_write "$CI_STUB_CHECKS" '[
    {"name":"lint","bucket":"pending","link":"https://example.invalid/1","workflow":"CI"}]'
  ship_ci --pr 7 --run-id r1 --interval 1 --timeout 1
  [ "$status" -eq 3 ] || fail "the watch did not exit on the timeout code: $status"
  jq -e '.stages.ci.status == "timeout"' "$ledger" >/dev/null ||
    fail "the timeout was not recorded in the ledger: $(jq -c .stages "$ledger")"

  # The ledger's --ci door refuses anything that is not a JSON object.
  run "$SHIP_DIR/exact_scripts/executable_ship-state" set-stage r1 --ci 'not json'
  [ "$status" -ne 0 ] || fail "set-stage --ci accepted a non-object: $output"
}
