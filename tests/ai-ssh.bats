#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The agent-ssh tests use `run --separate-stderr`; without this bats emits BW02.
bats_require_minimum_version 1.5.0

# agent-ssh: socket join, close and list behavior over a stubbed ssh.

# One call gives a test the whole agent-ssh fixture: stub ssh, fake HOME and XDG
# config, socket and per-target marker dirs and empty argv/call logs, with
# SOCKETS/LIVE/ARGV/CALLS/TOOL left visible to the caller. The stub touches the
# marker on create because the script re-checks liveness after starting a master,
# and removes it on exit so a second --close --all sees nothing live. No real ssh,
# no network, and no real ~/.ssh or ~/.local/share/ssh is touched.
agent_ssh_setup() {
  SOCKETS="$BATS_TEST_TMPDIR/sockets"
  LIVE="$BATS_TEST_TMPDIR/live"
  ARGV="$BATS_TEST_TMPDIR/argv"
  CALLS="$BATS_TEST_TMPDIR/calls"
  TOOL="$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent-ssh"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/xdg" "$SOCKETS" "$LIVE"
  : >"$ARGV" && : >"$CALLS"
  cat >"$BATS_TEST_TMPDIR/bin/ssh" <<'STUB'
#!/bin/sh
last=''
for arg in "$@"; do last="$arg"; done
printf '%s\n' "$*" >>"$SSH_CALLS"
case " $* " in
*" -G "*) printf 'controlpath %s/%s:22\n' "$SSH_AGENT_JOIN_DIR" "$last" ;;
*" -O check "*) [ -f "$LIVE_DIR/$last" ] ;;
*" -O exit "*)
  printf '%s\n' "$*" >>"$SSH_ARGV"
  rm -f "$LIVE_DIR/$last"
  ;;
*" -M "*)
  printf '%s\n' "$*" >>"$SSH_ARGV"
  if [ "$last" = "${SSH_FAIL_TARGET:-}" ]; then exit 255; fi
  : >"$LIVE_DIR/$last"
  ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/ssh"
}

agent_ssh_run() {
  run --separate-stderr env PATH="$BATS_TEST_TMPDIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR/home" \
    XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" SSH_AGENT_JOIN_DIR="$SOCKETS" SSH_ARGV="$ARGV" \
    SSH_CALLS="$CALLS" LIVE_DIR="$LIVE" "$TOOL" "$@"
}

# bats test_tags=slow
@test "agent-ssh prints only resolved socket paths, one per target, in order" {
  agent_ssh_setup
  : >"$LIVE/test@example.net"

  agent_ssh_run test@example.net
  [ "$status" -eq 0 ] || fail "joining a live master failed: $stderr"
  [ "$output" = "$SOCKETS/test@example.net:22" ] || fail "stdout must be the resolved path alone, got: $output"
  [ ! -s "$ARGV" ] || fail "a live master must not be started again: $(cat "$ARGV")"
  [[ "$stderr" == *"reusing"* ]] || fail "no reuse notice on stderr: $stderr"

  agent_ssh_run alpha.example.net beta.example.net
  [ "$status" -eq 0 ] || fail "joining two targets failed: $stderr"
  [ "$output" = "$(printf '%s\n%s' "$SOCKETS/alpha.example.net:22" "$SOCKETS/beta.example.net:22")" ] ||
    fail "stdout must be both resolved paths in target order, got: $output"
  [ "$(grep -c -- '-M -N -f' "$ARGV")" -eq 2 ] || fail "both masters were not started: $(cat "$ARGV")"

  export SSH_FAIL_TARGET=down.example.net
  agent_ssh_run gamma.example.net down.example.net delta.example.net
  [ "$status" -ne 0 ] || fail "a failing target did not fail the run: $output"
  [ "$output" = "$(printf '%s\n%s' "$SOCKETS/gamma.example.net:22" "$SOCKETS/delta.example.net:22")" ] ||
    fail "the joined sockets were not printed: $output"
  [[ "$stderr" == *"down.example.net"* ]] || fail "the failed target was not reported on stderr: $stderr"
}

# bats test_tags=slow
@test "agent-ssh starts a detached master with the requested persist window" {
  agent_ssh_setup

  agent_ssh_run test@example.net
  [ "$status" -eq 0 ] || fail "starting a master failed: $stderr"
  [ "$output" = "$SOCKETS/test@example.net:22" ] || fail "stdout must be the resolved path alone, got: $output"
  local recorded
  recorded="$(cat "$ARGV")"
  [[ "$recorded" == *"-M -N -f"* ]] || fail "the master was not started detached: $recorded"
  [[ "$recorded" == *"ControlMaster=yes"* ]] || fail "ControlMaster was not set: $recorded"
  [[ "$recorded" == *"ControlPersist=10m"* ]] || fail "the default persist window was not forwarded: $recorded"

  agent_ssh_run --ttl 2h other@example.net
  [ "$status" -eq 0 ] || fail "agent-ssh --ttl 2h failed: $stderr"
  [[ "$(cat "$ARGV")" == *"ControlPersist=2h other@example.net"* ]] || fail "--ttl 2h did not reach ControlPersist: $(cat "$ARGV")"
}

# bats test_tags=slow
@test "agent-ssh --close stops masters and prints nothing" {
  agent_ssh_setup
  : >"$LIVE/test@example.net"

  agent_ssh_run --close test@example.net
  [ "$status" -eq 0 ] || fail "closing a live master failed: $stderr"
  [ -z "$output" ] || fail "--close must leave stdout empty, got: $output"
  [[ "$(cat "$ARGV")" == *"-O exit"* ]] || fail "the master was never asked to exit: $(cat "$ARGV")"

  agent_ssh_run --close ghost@example.net
  [ "$status" -ne 0 ] || fail "--close with no master exited 0: $output"
  [ -z "$output" ] || fail "--close must leave stdout empty, got: $output"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 1 ] || fail "an exit request was sent to no master: $(cat "$ARGV")"

  : >"$SOCKETS/alpha@example.net:22" && : >"$SOCKETS/beta@example.net:22" && touch "$SOCKETS/.keep"
  : >"$LIVE/alpha@example.net" && : >"$LIVE/beta@example.net"

  agent_ssh_run --close --all
  [ "$status" -eq 0 ] || fail "--close --all with live masters exited $status: $stderr"
  [ -z "$output" ] || fail "--close --all must leave stdout empty, got: $output"
  [[ "$stderr" != *".keep"* ]] || fail "--close --all must never report the keep file: $stderr"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 3 ] || fail "both masters were not closed: $(cat "$ARGV")"

  agent_ssh_run --close --all
  [ "$status" -eq 0 ] || fail "--close --all with nothing live exited $status: $stderr"
  [ "$(grep -c -- '-O exit' "$ARGV")" -eq 3 ] || fail "a stale socket was asked to exit again: $(cat "$ARGV")"
}

# bats test_tags=slow
@test "agent-ssh refuses targets from the refuse file without calling ssh" {
  agent_ssh_setup
  local refuse="$BATS_TEST_TMPDIR/xdg/agent-ssh/refuse"
  mkdir -p "$BATS_TEST_TMPDIR/xdg/agent-ssh"
  # Blank lines and # comments are skipped, the rest are globs over the target.
  printf '# kept off the shared jump box\n\nbank-*\n' >"$refuse"

  agent_ssh_run bank-01.example.net
  [ "$status" -ne 0 ] || fail "a refused target was joined: $output"
  [ -z "$output" ] || fail "a refusal must leave stdout empty, got: $output"
  [[ "$stderr" == *"$refuse"* && "$stderr" == *"bank-*"* ]] || fail "the refusal did not name the file and the pattern: $stderr"
  [ ! -s "$CALLS" ] || fail "a refused target still reached ssh: $(cat "$CALLS")"

  agent_ssh_run alpha.example.net bank-01.example.net
  [ "$status" -ne 0 ] || fail "a batch with a refused target was joined: $output"
  [ -z "$output" ] || fail "a refusal must leave stdout empty, got: $output"
  [[ "$stderr" == *"$refuse"* && "$stderr" == *"bank-*"* ]] || fail "the batch refusal did not name the file and the pattern: $stderr"
  [ ! -s "$CALLS" ] || fail "a refused batch still reached ssh: $(cat "$CALLS")"
}

# bats test_tags=slow
@test "agent-ssh --help exits 0 and usage mistakes exit 2" {
  agent_ssh_setup

  agent_ssh_run --help
  [ "$status" -eq 0 ] || fail "--help exited $status: $output"
  [[ "$output" == *"Usage: agent-ssh"* ]] || fail "--help printed no usage: $output"

  # Unknown flag, no target, valueless --ttl, --all without --close, --close
  # without a target, --list with --close.
  local args
  for args in '--nope test@example.net' '' '--ttl' '--all' '--close' '--list --close'; do
    # shellcheck disable=SC2086
    agent_ssh_run $args
    [ "$status" -eq 2 ] || fail "agent-ssh $args exited $status, expected 2: $stderr"
  done
}

# bats test_tags=slow
@test "agent-ssh --list reports live and stale sockets and skips the keep file" {
  agent_ssh_setup
  : >"$SOCKETS/alpha@example.net:22" && : >"$SOCKETS/beta@example.net:22" && touch "$SOCKETS/.keep"
  : >"$LIVE/alpha@example.net"

  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list failed: $stderr"
  [ "$output" = "$(printf 'alpha@example.net\tlive\nbeta@example.net\tstale')" ] ||
    fail "--list must print target<TAB>live|stale, got: $output"
  [[ "$output" != *".keep"* ]] || fail "--list must never print a dotfile entry: $output"

  rm "$SOCKETS"/* "$SOCKETS/.keep"
  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list on an empty directory exited $status: $stderr"
  [ -z "$output" ] || fail "--list printed an absent entry: $output"

  rmdir "$SOCKETS"
  agent_ssh_run --list
  [ "$status" -eq 0 ] || fail "--list on a missing directory exited $status: $stderr"
  [ -z "$output" ] || fail "--list printed a missing directory: $output"
}
