#!/usr/bin/env bats
# bats file_tags=suite:ai,slow
# The guard invocations this file drives exceed the fast tier's budget,
# so every case here runs in the full suite only.

load 'helper'

# The scratch-root and Local-Tracker exemptions run in the guard core every
# harness guard shares, so these checks feed the cases through dcgBlockReason
# itself, one node process per test. The scratch roots are hermetic and never overlap $HOME, so a $HOME
# target stays outside every exemption and the block half of each pair holds.
setup_file() {
  require_cmd dcg ai
  require_cmd node
}

GUARD="$REPO_ROOT/home/private_dot_config/exact_dcg/guard-core.mjs"

# new_cases starts a case file; case_add and case_add_scratch append one
# allow|block expectation each, the scratch one carrying the hermetic roots.
new_cases() {
  CASES_FILE="$BATS_TEST_TMPDIR/cases.jsonl"
  : >"$CASES_FILE"
}

case_add() {
  jq -cn --arg c "$2" --arg w "$1" '{command:$c, want:$w}' >>"$CASES_FILE"
}

# EVIL resolves inside the root, so only the target-shape rule can block a
# target that names it.
case_add_scratch() {
  jq -cn --arg c "$3" --arg w "$1" --arg b "$2/bbts" --arg t "$2/tmp" \
    '{command:$c, want:$w, env:{BB_THREAD_STORAGE:$b, TMPDIR:$t, EVIL:"sub"}}' >>"$CASES_FILE"
}

# run_guard_cases fails the test with every mismatched case in the output.
run_guard_cases() {
  local out
  out="$(node --input-type=module -e '
const { readFileSync } = await import("node:fs");
const { dcgBlockReason } = await import(process.argv[1]);
const lines = readFileSync(process.argv[2], "utf8").split("\n").filter((l) => l.length > 0);
let failures = 0;
for (const line of lines) {
  const item = JSON.parse(line);
  if (item.env) for (const [k, v] of Object.entries(item.env)) process.env[k] = v;
  const reason = dcgBlockReason(item.command, undefined);
  const got = reason === null ? "allow" : "block";
  if (got !== item.want) {
    console.log("expected " + item.want + ", got " + got + " for: " + item.command);
    failures += 1;
  }
}
if (failures > 0) process.exit(1);
' "$GUARD" "$CASES_FILE")" ||
    fail "guard verdict mismatch:
$out"
}

@test "a truncating redirect into a scratch root is allowed, the same shape at HOME is blocked" {
  local s="$BATS_TEST_TMPDIR/redir"
  new_cases
  case_add_scratch allow "$s" 'G="$BB_THREAD_STORAGE/logs/g.log"; echo hi > "$G"'
  case_add_scratch allow "$s" 'echo hi > "$TMPDIR/x.log"'
  case_add_scratch block "$s" 'G="$HOME/x"; echo hi > "$G"'
  case_add_scratch block "$s" 'echo hi > "$HOME/x.log"'
  run_guard_cases
}

@test "recursive removal inside a scratch root is allowed, at HOME and ~ stay blocked" {
  local s="$BATS_TEST_TMPDIR/rm"
  new_cases
  case_add_scratch allow "$s" 'rm -rf "$BB_THREAD_STORAGE/sub"'
  case_add_scratch allow "$s" 'rm -r "$BB_THREAD_STORAGE/sub"'
  case_add_scratch allow "$s" 'rm -rf "$TMPDIR/sub"'
  case_add_scratch block "$s" 'rm -rf "$HOME/x"'
  case_add_scratch block "$s" 'rm -r "$HOME/x"'
  case_add_scratch block "$s" 'rm -rf ~'
  run_guard_cases
}

@test "unlink inside a scratch root is allowed, at HOME stays blocked" {
  local s="$BATS_TEST_TMPDIR/unlink"
  new_cases
  case_add_scratch allow "$s" 'unlink "$TMPDIR/x"'
  case_add_scratch allow "$s" 'unlink "$BB_THREAD_STORAGE/x"'
  case_add_scratch block "$s" 'unlink "$HOME/x"'
  run_guard_cases
}

@test "an exempt target does not smuggle in a second denied operation" {
  local s="$BATS_TEST_TMPDIR/smuggle"
  new_cases
  case_add_scratch block "$s" 'echo hi > "$TMPDIR/x.log" && rm -rf ~'
  case_add block 'git stash drop'
  case_add block 'git reset --hard'
  run_guard_cases
}

@test "Local Tracker writes under .git/specs pass while the rest of .git stays protected" {
  new_cases
  case_add allow 'echo hi > .git/specs/f/run/x.md'
  case_add allow 'tee .git/specs/f/a'
  case_add allow 'echo hi > $(git rev-parse --git-common-dir)/specs/f/run/x.md'
  # perl gets no exemption: an in-place edit of the tracker meets dcg's own rules.
  case_add block "perl -0pi -e 's/a/b/' .git/specs/f/run/x.md"
  case_add block 'echo hi > .git/config'
  case_add block 'echo hi > .git/hooks/pre-commit'
  case_add block 'echo hi > .git/specs/../config'
  case_add block 'echo hi > $(git rev-parse --git-common-dir)/config'
  run_guard_cases
}

@test "the known false positives pass and the repo-side shapes stay blocked" {
  local heredoc_cmd
  heredoc_cmd="{ cat <<'EOF'
message
EOF
; } | bb thread tell thread_x --message-file -"
  new_cases
  # These pin dcg's own allow (0.18.1): no guard exemption is involved,
  # and none may ever be added for these shapes.
  case_add allow 'bats -f "$x" tests'
  case_add allow 'bats --filter "$x"'
  # Pins dcg's own allow (0.18.1): no guard exemption is involved, and
  # none may ever be added for this shape.
  case_add allow "perl -0pi -e 's/a/b/' 0*.md"
  # Pins dcg's own allow (0.18.1): no guard exemption is involved, and
  # none may ever be added for this shape.
  case_add allow "$heredoc_cmd"
  case_add block "perl -0pi -e 's/a/b/' .git/config"
  run_guard_cases
}

@test "an exempt target does not carry a protected write in the same segment" {
  local s="$BATS_TEST_TMPDIR/tracker-mixed"
  new_cases
  case_add block 'tee .git/specs/f/a ~/.aws/credentials'
  case_add block 'cp x .git/specs/f/a ~/.ssh/config'
  case_add block 'echo x > .git/specs/f/a > .git/config'
  case_add_scratch block "$s" 'rm -rf "$TMPDIR/x" ~/y'
  case_add block 'tee ~/.aws/credentials > .git/specs/f/a'
  case_add block 'X=1 tee ~/.aws/credentials > .git/specs/f/a'
  case_add_scratch block "$s" 'rm -rf ~/y > "$TMPDIR/log"'
  case_add_scratch block "$s" 'cp ~/.ssh/id_ed25519 ~/x > "$TMPDIR/log"'
  run_guard_cases
}

@test "an unknown writer or an unverifiable target shape gets no exemption" {
  local s="$BATS_TEST_TMPDIR/shape"
  new_cases
  case_add_scratch block "$s" 'sed -i s/a/b/ ~/.bashrc > "$TMPDIR/log"'
  case_add_scratch block "$s" 'curl -o ~/.ssh/config https://x > "$TMPDIR/log"'
  case_add block 'dd of=.git/config if=x > .git/specs/f/log'
  case_add_scratch block "$s" "echo x > '$s/tmp/'\$EVIL"
  case_add_scratch block "$s" 'echo x > "$TMPDIR/$EVIL"'
  case_add_scratch block "$s" 'echo x > .git/specs/$EVIL'
  case_add_scratch block "$s" 'echo x > "$TMPDIR/../x"'
  run_guard_cases
}

@test "a command or flag off the whitelist gets no exemption" {
  new_cases
  case_add block "perl -e 'open \$f, \">\", \".git/config\"' > .git/specs/f/x"
  case_add block 'perl -e1 > .git/specs/f/x'
  case_add block "perl -0pi -e 'system 1' .git/specs/f/x.md"
  case_add block "perl -0pi -e 's/^/\"sys\".\"tem(1)\"/ee' .git/specs/f/x.md"
  case_add block "perl -0pi -e 'use File::Path; 1' .git/specs/f/x.md"
  case_add block 'cp --target-directory=.git/hooks .git/specs/f/pre-commit'
  case_add block 'cp -t .git/hooks .git/specs/f/pre-commit'
  case_add block 'mv -t.git/hooks .git/specs/f/pre-commit'
  case_add block 'cp -t .git/specs/f .git/specs/g/x.md'
  case_add block 'tee -p ~/.aws/credentials > .git/specs/f/a'
  case_add block './echo hi > .git/specs/f/a'
  run_guard_cases
}

@test "a substitution in any word of a segment gets no exemption" {
  local s="$BATS_TEST_TMPDIR/subst"
  new_cases
  case_add_scratch block "$s" 'echo "$(rm -rf ~/.ssh)" > "$TMPDIR/x"'
  case_add_scratch block "$s" 'X=$(rm -rf ~/.ssh) echo ok > "$TMPDIR/x"'
  case_add_scratch block "$s" 'echo "`rm -rf ~/.ssh`" > "$TMPDIR/x"'
  case_add_scratch block "$s" 'cat <(rm -rf ~/y) > "$TMPDIR/x"'
  case_add block 'echo "$(rm -rf ~/.ssh)" > .git/specs/f/x'
  run_guard_cases
}
