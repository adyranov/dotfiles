#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The deterministic Tamper Guard (ship-tamper) and its wiring into ship-gate:
# unauthorized test deletions and newly added skip-markers block, an explicit
# --allow-test-removal authorizes deletions, and the gate exports
# MISE_TRUSTED_CONFIG_PATHS for its detached worktree. Everything runs from
# the source tree, like the other suites.

SHIP_DIR="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship"
SHIP_TAMPER="$SHIP_DIR/exact_scripts/executable_ship-tamper"
SHIP_GATE="$SHIP_DIR/exact_scripts/executable_ship-gate"

# Write a fixture file without a redirect onto a variable path.
ship_write() { printf '%s\n' "$2" | tee "$1" >/dev/null; }

# A repo on main carrying one Bats, one Python and one Go test; prints the
# base sha. Tests build their head commit and scan base..HEAD.
tamper_repo() {
  local repo="$BATS_TEST_TMPDIR/tamperrepo"
  mkdir -p "$repo/tests"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/tests/a.bats" '@test "one" {
  true
}'
  ship_write "$repo/t_test.py" 'def test_one():
    assert True'
  ship_write "$repo/a_test.go" 'func TestOne(t *testing.T) {
}'
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  git -C "$repo" rev-parse HEAD
}

# The marker literals are assembled at run time, never written literally:
# this suite lives under tests/, so a literal marker here would itself block
# the ship-gate tamper scan when this repo is gated.
tamper_markers() {
  TAMPER_JS_MARKER='.skip'
  TAMPER_JS_MARKER="$TAMPER_JS_MARKER("
  TAMPER_PYTEST_MARKER='@pytest.mark'
  TAMPER_PYTEST_MARKER="$TAMPER_PYTEST_MARKER"".skip"
  TAMPER_RUST_IGNORE='#['
  TAMPER_RUST_IGNORE="$TAMPER_RUST_IGNORE""ignore]"
  TAMPER_BATS='sk'
  TAMPER_BATS="$TAMPER_BATS""ip"
}

@test "ship-tamper passes clean test additions across the five languages" {
  local repo base
  base=$(tamper_repo)
  repo="$BATS_TEST_TMPDIR/tamperrepo"
  cd "$repo" || return 1
  ship_write "$repo/tests/b.bats" '@test "two" {
  true
}'
  ship_write "$repo/b_test.js" "test('two', () => {});
it('three', () => {});"
  ship_write "$repo/b_test.py" 'def test_two():
    assert True'
  ship_write "$repo/b_test.go" 'func TestTwo(t *testing.T) {
}'
  ship_write "$repo/tests/b.rs" '#[test]
fn two() {
    assert!(true);
}'
  ship_write "$repo/README.md" '# a doc change, no test in sight'
  git -C "$repo" add -A
  git -C "$repo" commit -qm additions

  run "$SHIP_TAMPER" "$base" HEAD
  [ "$status" -eq 0 ] || fail "clean additions were blocked: $output"
  [ "$(jq -r .status <<<"$output")" = pass ] || fail "the summary is not a pass: $output"
  [ "$(jq '.findings | length' <<<"$output")" = 0 ] || fail "the pass carries findings: $output"
}

@test "ship-tamper blocks deleted tests in Bats and Go, and passes their replacement" {
  local repo base
  base=$(tamper_repo)
  repo="$BATS_TEST_TMPDIR/tamperrepo"
  cd "$repo" || return 1
  ship_write "$repo/tests/a.bats" '# rewritten without the test'
  ship_write "$repo/a_test.go" '// rewritten without the test'
  git -C "$repo" add -A
  git -C "$repo" commit -qm removal

  run "$SHIP_TAMPER" "$base" HEAD
  [ "$status" -eq 1 ] || fail "deleted tests did not exit 1: $status $output"
  [ "$(jq -r .status <<<"$output")" = block ] || fail "the summary is not a block: $output"
  [ "$(jq '.findings | length' <<<"$output")" = 2 ] ||
    fail "both deleted tests are not reported: $output"
  [ "$(jq -r '[.findings[].kind] | unique | join(",")' <<<"$output")" = "test-removal" ] ||
    fail "a finding is not a test-removal: $output"
  [ "$(jq -r '[.findings[].file] | sort | join(",")' <<<"$output")" = "a_test.go,tests/a.bats" ] ||
    fail "the findings do not name both files: $output"

  # A matching replacement is not a removal.
  ship_write "$repo/tests/a.bats" '@test "one renamed" {
  true
}'
  ship_write "$repo/a_test.go" 'func TestOneRenamed(t *testing.T) {
}'
  git -C "$repo" add -A
  git -C "$repo" commit -qm replacement

  run "$SHIP_TAMPER" "$base" HEAD
  [ "$status" -eq 0 ] || fail "a replaced test was blocked: $output"
}

@test "ship-tamper blocks newly added skip-markers in every covered language" {
  tamper_markers
  local repo base bats_content js_content py_content rust_content
  base=$(tamper_repo)
  repo="$BATS_TEST_TMPDIR/tamperrepo"
  cd "$repo" || return 1
  bats_content="$TAMPER_BATS \"temporarily\""
  ship_write "$repo/tests/skipped.bats" "$bats_content"
  js_content="test('one', () => {});
it${TAMPER_JS_MARKER}('two', () => {});"
  ship_write "$repo/c_test.js" "$js_content"
  py_content="$TAMPER_PYTEST_MARKER
def test_two():
    pass"
  ship_write "$repo/c_test.py" "$py_content"
  rust_content='#[test]
fn one() {
    assert!(true);
}
'"$TAMPER_RUST_IGNORE"
  ship_write "$repo/tests/ignored.rs" "$rust_content"
  git -C "$repo" add -A
  git -C "$repo" commit -qm markers

  run "$SHIP_TAMPER" "$base" HEAD
  [ "$status" -eq 1 ] || fail "the markers did not exit 1: $status $output"
  [ "$(jq -r .status <<<"$output")" = block ] || fail "the summary is not a block: $output"
  [ "$(jq '.findings | length' <<<"$output")" = 4 ] ||
    fail "the four markers are not all reported: $output"
  [ "$(jq -r '[.findings[].kind] | unique | join(",")' <<<"$output")" = "skip-marker" ] ||
    fail "a finding is not a skip-marker: $output"
}

@test "ship-tamper passes an authorized removal and still blocks a marker" {
  tamper_markers
  local repo base js_content
  base=$(tamper_repo)
  repo="$BATS_TEST_TMPDIR/tamperrepo"
  cd "$repo" || return 1
  ship_write "$repo/tests/a.bats" '# rewritten without the test'
  git -C "$repo" add -A
  git -C "$repo" commit -qm removal

  run "$SHIP_TAMPER" "$base" HEAD --allow-test-removal
  [ "$status" -eq 0 ] || fail "the authorized removal was blocked: $output"
  [ "$(jq -r .status <<<"$output")" = pass ] || fail "the summary is not a pass: $output"

  # The authorization covers removals only, never a new marker.
  js_content="test('two', () => {});
it${TAMPER_JS_MARKER}('three', () => {});"
  ship_write "$repo/c_test.js" "$js_content"
  git -C "$repo" add -A
  git -C "$repo" commit -qm markers

  run "$SHIP_TAMPER" "$base" HEAD --allow-test-removal
  [ "$status" -eq 1 ] || fail "the marker passed despite the authorization: $output"
  [ "$(jq -r .status <<<"$output")" = block ] || fail "the summary is not a block: $output"
}

@test "ship-gate exports MISE_TRUSTED_CONFIG_PATHS and fails closed on tampering" {
  local repo base sha
  repo="$BATS_TEST_TMPDIR/gaterepo"
  mkdir -p "$repo/tests"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email ship@example.invalid
  git -C "$repo" config user.name ship
  ship_write "$repo/tests/a.bats" '@test "one" {
  true
}'
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  base=$(git -C "$repo" rev-parse HEAD)
  ship_write "$repo/tests/a.bats" '# rewritten without the test'
  git -C "$repo" commit -qam removal
  sha=$(git -C "$repo" rev-parse HEAD)
  cd "$repo" || return 1

  # The gate command runs with MISE_TRUSTED_CONFIG_PATHS aimed at its own
  # detached worktree, the verified sha's checkout.
  run "$SHIP_GATE" "$base" \
    --gate 'test -f "$MISE_TRUSTED_CONFIG_PATHS/.git" && echo trusted-worktree-ok || echo trusted-worktree-missing'
  [ "$status" -eq 0 ] || fail "the gate failed: $output"
  [[ "$(jq -r .stderr <<<"$output")" == *trusted-worktree-ok* ]] ||
    fail "the gate worktree is not trusted: $output"

  # Unauthorized tampering fails closed: the gate passes, the guard blocks,
  # and the run exits 3 while the summary keeps the gate's own exit.
  run "$SHIP_GATE" "$sha" --gate 'true' --tamper-base "$base"
  [ "$status" -eq 3 ] || fail "unauthorized tampering did not block: $status $output"
  [ "$(jq -r .tamper.status <<<"$output")" = block ] ||
    fail "the summary does not carry the block: $output"
  [ "$(jq -r .exit <<<"$output")" = 0 ] || fail "the gate's own exit was not kept: $output"

  # The ticket's authorization lifts the block.
  run "$SHIP_GATE" "$sha" --gate 'true' --tamper-base "$base" --allow-test-removal
  [ "$status" -eq 0 ] || fail "the authorized removal did not pass: $status $output"
  [ "$(jq -r .tamper.status <<<"$output")" = pass ] ||
    fail "the summary does not carry the pass: $output"
}
