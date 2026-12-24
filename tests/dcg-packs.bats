#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# One dcg process answers every "<allow|deny> <command>" line of a fixture file,
# against the source packs; the literals stay in the file so this suite's own
# command line never trips the live guard. allow also accepts log.
check_dcg_cases() {
  local cases="$1" cfg="$BATS_TEST_TMPDIR/dcg-config.toml" line cmd verdicts v i=0
  local -a want=() cmds=()
  sed "s#~/.config/dcg/packs/\*.yaml#$REPO_ROOT/home/private_dot_config/exact_dcg/exact_packs/*.yaml#" \
    "$REPO_ROOT/home/private_dot_config/exact_dcg/config.toml" >"$cfg"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    want+=("${line%% *}")
    cmds+=("${line#* }")
  done <"$cases"
  verdicts="$(
    for cmd in "${cmds[@]}"; do
      jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}'
    done | env DCG_CONFIG="$cfg" DCG_FAIL_CLOSED=1 dcg hook --robot --batch | jq -r '.decision // "none"'
  )"
  while IFS= read -r v; do
    case "${want[$i]}:$v" in
      allow:allow | allow:log | deny:deny) ;;
      *) fail "expected ${want[$i]} for '${cmds[$i]}', got $v" ;;
    esac
    i=$((i + 1))
  done <<<"$verdicts"
  [ "$i" -eq "${#cmds[@]}" ] || fail "dcg answered $i of ${#cmds[@]} commands"
}

@test "the user packs allow routine read-only and test commands and keep catastrophic mutations denied" {
  require_cmd dcg
  check_dcg_cases "$REPO_ROOT/tests/fixtures/dcg-pack-cases.txt"
}

@test "rm -rf of macOS TMPDIR and project build dirs is allowed; catastrophic rm -rf, git and .git writes stay denied" {
  require_cmd dcg
  local cases="$BATS_TEST_TMPDIR/rm-cases.txt"
  cat >"$cases" <<'EOF'
allow rm -rf /var/folders/ab/cd1234/T/foo
allow rm -rf /private/var/folders/ab/cd1234/T/foo/bar
allow rm -rf "$TMPDIR/foo"
allow rm -rf ${TMPDIR}/foo
allow rm -rf build
allow rm -rf dist
allow rm -rf node_modules
allow rm -rf target
allow rm -rf .next
allow rm -rf ./build/
allow rm -rf packages/app/dist
allow rm -fr build dist
allow rm -r -f build
deny rm -rf /
deny rm -rf ~
deny rm -rf "$HOME"
deny rm -rf $HOME
deny rm -rf ..
deny rm -rf ../build
deny rm -rf $TMPDIR
deny rm -rf $TMPDIR/../..
deny rm -rf $TMPDIR/*
deny rm -rf /var/folders
deny rm -rf /var/folders/ab/cd1234/T/../../..
deny rm -rf $FOO
deny rm -rf build /
deny rm -rf build $HOME
deny rm -rf build; rm -rf /
deny rm -rf .git/build
deny git reset --hard
deny git clean -fdx
deny git push --force
deny echo x > .git/config
deny echo x > .git/hooks/pre-commit
deny tee .git/HEAD
EOF
  check_dcg_cases "$cases"
}

# The packs source tree is exact_, so chezmoi manages ~/.config/dcg/packs
# exactly: a pack that only exists in the destination is scheduled for removal.
# A whole-tree chezmoi status: a per-tree subprocess scan that exceeds the fast
# budget share, so it runs in the full suite only.
# bats test_tags=slow
@test "a stray pack under the destination packs directory is scheduled for removal" {
  require_cmd chezmoi
  local home="$BATS_TEST_TMPDIR/home" cfg="$BATS_TEST_TMPDIR/chezmoi.yaml"
  mkdir -p "$home/.config/dcg/packs"
  printf "%s\n" "id: user.cloud" >"$home/.config/dcg/packs/chezmoi-cloud.yaml"
  # Render the config as managed_targets does, hooks and cacheDir stripped; the
  # unregistered machine id keeps the minimal age-off profile off the operator key.
  DOTFILES_MACHINE_ID="unregistered-machine" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg" \
    chezmoi --config "$(render_config)" --source "$REPO_ROOT/home" execute-template --init \
    --override-data '{"profile":{"name":""}}' \
    -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null 2>/dev/null |
    sed '/^cacheDir:/d;/^hooks:$/,/\.init\.sh"$/d' >"$cfg"
  [ -s "$cfg" ] || fail "the chezmoi config render came back empty"
  run env HOME="$home" chezmoi --config "$cfg" --source "$REPO_ROOT" --destination "$home" \
    --override-data '{"toolchains":{"ai":true}}' --exclude=externals --refresh-externals=never status
  [ "$status" -eq 0 ] || fail "chezmoi status failed: $output"
  printf "%s\n" "$output" | grep -qF " D .config/dcg/packs/chezmoi-cloud.yaml" ||
    fail "the stray pack was not scheduled for removal: $(printf "%s\n" "$output" | grep "dcg/packs" | head -3)"
}
