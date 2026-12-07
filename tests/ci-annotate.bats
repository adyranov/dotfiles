#!/usr/bin/env bats
# bats file_tags=suite:ci

load 'helper'

SCRIPT="$REPO_ROOT/.github/scripts/annotate-suite-failures.sh"

# A file-level skip aborts test discovery, so the guard lives in setup().
setup() {
  [ -f "$SCRIPT" ] || skip "the container image ships no .github/ directory"
}

@test "each bats failure block becomes one annotation with file, line and message" {
  local log="$BATS_TEST_TMPDIR/two.log"
  cat >"$log" <<'EOF'
1..2
not ok 3 renders ubuntu matrix
# (in test file tests/render.bats, line 41)
#   `diff -u want got' failed
# --- want
not ok 4 installs jq
# (in test file tests/packages.bats, line 7)
# tags: suite:packages pkg:jq
#   missing jq
EOF
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "::error file=tests/render.bats,line=41,title=renders ubuntu matrix::\`diff -u want got' failed" ]
  [ "${lines[1]}" = "::error file=tests/packages.bats,line=7,title=installs jq::missing jq" ]
}

@test "a buildkit-prefixed docker build log keeps its test blocks" {
  local log="$BATS_TEST_TMPDIR/buildkit.log"
  cat >"$log" <<'EOF'
#15 44.73 1..2
#15 44.73 not ok 22 renders ubuntu matrix
#15 44.73 # (in test file tests/render.bats, line 41)
#15 44.73 #   `diff -u want got' failed
#15 44.73 not ok 23 installs jq
#15 44.73 # (in test file tests/packages.bats, line 7)
#15 44.73 # tags: suite:packages pkg:jq
#15 44.73 #   missing jq
EOF
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "::error file=tests/render.bats,line=41,title=renders ubuntu matrix::\`diff -u want got' failed" ]
  [ "${lines[1]}" = "::error file=tests/packages.bats,line=7,title=installs jq::missing jq" ]
}

@test "a cell name labels the annotation title" {
  local log="$BATS_TEST_TMPDIR/cell.log" tail_log="$BATS_TEST_TMPDIR/cell-tail.log"
  cat >"$log" <<'EOF'
not ok 1 renders ubuntu matrix
# (in test file tests/render.bats, line 41)
#   `diff -u want got' failed
EOF
  run env CELL=host-macos-26 sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "::error file=tests/render.bats,line=41,title=host-macos-26: renders ubuntu matrix::\`diff -u want got' failed" ]

  # The non-bats fallback carries the cell too, so a docker build failure names it.
  printf 'ERROR: failed to solve: exit code: 2\n' >"$tail_log"
  run env CELL=docker-archlinux sh "$SCRIPT" "$tail_log"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "::error title=docker-archlinux: CI failure::ERROR: failed to solve: exit code: 2" ]
}

# bats test_tags=slow
@test "an empty log stays silent" {
  local log="$BATS_TEST_TMPDIR/clean.log"
  : >"$log"
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "more than ten failures keep ten annotations and name the remainder" {
  local log="$BATS_TEST_TMPDIR/fifteen.log" i=1
  while [ "$i" -le 15 ]; do
    printf 'not ok %s case %s\n# (in test file tests/render.bats, line %s)\n#   boom %s\n' "$i" "$i" "$i" "$i"
    i=$((i + 1))
  done >"$log"
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 10 ]
  [ "${lines[9]}" = "::error title=15 test failures::… and 6 more failing tests, see the job log" ]
}

@test "a bats failure block names the fail message, not the location line" {
  local log="$BATS_TEST_TMPDIR/bats.log"
  cat >"$log" <<'EOF'
1..1
not ok 615 nono why and live sandbox
# (in test file tests/ai.bats, line 615)
#   `[ "$w_status" = "denied" ] || fail "nono why (pi write /x) = $w_status (want denied)"' failed
# nono why (pi write /x) = allowed (want denied)
EOF
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == "::error file=tests/ai.bats,line=615,title=nono why and live sandbox::"* ]]
  [[ "${lines[0]}" == *"nono why (pi write /x) = allowed (want denied)"* ]]
  [[ "${lines[0]}" != *"(in test file"* ]]
}

@test "a docker build failure annotates the ERROR line, not the tail" {
  local log="$BATS_TEST_TMPDIR/docker.log"
  cat >"$log" <<'EOF'
#7 [5/6] RUN make -C pkg install
#7 4.512 make: *** No rule to make target 'install'.
#8 ERROR: process "/bin/sh -c make -C pkg install" did not complete successfully: exit code: 2
------
DONE 4.6s
------
> [5/6] RUN make -C pkg install:
------
ERROR: failed to solve: process "/bin/sh -c make -C pkg install" did not complete successfully: exit code: 2
EOF
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == "::error title=CI failure::"* ]]
  [[ "${lines[0]}" == *"ERROR: failed to solve: process \"/bin/sh -c make -C pkg install\""* ]]
  [[ "${lines[0]}" != *"DONE 4.6s"* ]]
}

@test "% is escaped and a non-bats log tail keeps one line" {
  local log="$BATS_TEST_TMPDIR/escape.log" tail_log="$BATS_TEST_TMPDIR/install.log"
  printf 'not ok 1 disk\n# (in test file tests/config.bats, line 3)\n#   disk 90%% full, retry\n' >"$log"
  run sh "$SCRIPT" "$log"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "::error file=tests/config.bats,line=3,title=disk::disk 90%25 full, retry" ]

  # No bats failure block: with no error line, the log tail is the only evidence there is.
  printf '+ ./install.sh --data=false\nfatal: no git\n' >"$tail_log"
  run sh "$SCRIPT" "$tail_log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "::error title=CI failure::+ ./install.sh --data=false%0Afatal: no git" ]
}
