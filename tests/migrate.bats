#!/usr/bin/env bats
# bats file_tags=suite:migrate

load 'helper'

# One fixture host with the agy/paseo/bb toolchains on; a case turns on or off the
# pair it cares about with --override-data. The script honours $HOME, so every case
# points HOME at a fake home, and destDir is that same fake home so no stray apply
# can reach the operator's tree.
setup() {
  script_src="$REPO_ROOT/home/.chezmoiscripts/before/run_onchange_before_10_migrate-app-state.sh.tmpl"
  home="$BATS_TEST_TMPDIR/home"
  cfg="$BATS_TEST_TMPDIR/chezmoi.yaml"
  script="$BATS_TEST_TMPDIR/migrate.sh"
  mkdir -p "$home"
  cat >"$cfg" <<EOF
# Purpose-built render config: a fixture host, never the applied chezmoi.yaml.
destDir: "$home"
sourceDir: "$REPO_ROOT/home"
data:
  host:
    home: "$home"
  toolchains:
    agy: true
    paseo: true
    bb: true
EOF
}

# Render the before-script, with $1 as the optional --override-data JSON.
render_script() {
  # The script acts on $HOME, and the state marker is computed from it, so the
  # render must see the same tree.
  if [ -n "${1:-}" ]; then
    HOME="$home" chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template \
      --override-data "$1" -f "$script_src" >"$script"
  else
    HOME="$home" chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template -f "$script_src" >"$script"
  fi
  [ -s "$script" ] || fail "the migrate script rendered empty for $script_src"
}

@test "a real app-state dir moves to its XDG path and the legacy name becomes a symlink" {
  render_script
  mkdir -p "$home/.gemini/history"
  printf '{"login":true}\n' >"$home/.gemini/oauth_creds.json"
  printf 'one session\n' >"$home/.gemini/history/history.jsonl"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the fresh move failed: $output"
  [[ "$output" == *"Moved $home/.gemini to $home/.config/gemini"* ]] ||
    fail "the move was not reported: $output"
  assert_file_exists "$home/.config/gemini/oauth_creds.json"
  assert_file_exists "$home/.config/gemini/history/history.jsonl"
  assert_symlink_resolves "$home/.gemini" "$home/.config/gemini"
}

# bats test_tags=slow
@test "the next apply re-runs the script and it moves nothing and says nothing" {
  render_script
  mkdir -p "$home/.gemini"
  printf '{"login":true}\n' >"$home/.gemini/oauth_creds.json"
  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the first run failed: $output"
  # Inodes, not mtimes: unchanged inodes are the portable proof that nothing was
  # re-moved or rebuilt, which is what a no-op has to guarantee.
  target_ino="$(ls -di "$home/.config/gemini" | awk '{print $1}')"
  creds_ino="$(ls -di "$home/.config/gemini/oauth_creds.json" | awk '{print $1}')"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the second run failed: $output"
  [ -z "$output" ] || fail "the second run was not silent: $output"
  [ "$target_ino" = "$(ls -di "$home/.config/gemini" | awk '{print $1}')" ] ||
    fail "the second run rebuilt the moved tree"
  [ "$creds_ino" = "$(ls -di "$home/.config/gemini/oauth_creds.json" | awk '{print $1}')" ] ||
    fail "the second run rewrote the moved login state"
  assert_symlink_resolves "$home/.gemini" "$home/.config/gemini"
}

@test "the migrate script changes only when a path it would act on changes" {
  local first
  render_script
  first="$(cat "$script")"
  render_script
  [ "$first" = "$(cat "$script")" ] || fail "the script changed with nothing pending"

  # A legacy path reappearing as a real tree is the case run_onchange would sleep
  # through, so it has to move the script's content.
  mkdir -p "$home/.gemini"
  render_script
  [ "$first" != "$(cat "$script")" ] || fail "a reappearing legacy tree did not change the script"
  grep -Fq '.gemini=dir' "$script" \
    || fail "the state marker does not name the reappeared tree: $(grep '^# state:' "$script")"
}

@test "two live trees stop the apply, name both paths, and leave both alone" {
  render_script
  mkdir -p "$home/.paseo" "$home/.local/share/paseo"
  printf 'daemon-keypair\n' >"$home/.paseo/daemon-keypair.json"
  printf 'live config\n' >"$home/.local/share/paseo/config.json"

  run env HOME="$home" bash "$script"
  [ "$status" -ne 0 ] || fail "two live trees did not stop the apply: $output"
  [[ "$output" == *"$home/.paseo"* ]] || fail "the failure did not name the legacy path: $output"
  [[ "$output" == *"$home/.local/share/paseo"* ]] ||
    fail "the failure did not name the XDG path: $output"
  [ "$(cat "$home/.paseo/daemon-keypair.json")" = daemon-keypair ] ||
    fail "the legacy tree was modified by the refused move"
  [ "$(cat "$home/.local/share/paseo/config.json")" = 'live config' ] ||
    fail "the XDG tree was modified by the refused move"
}

@test "a host without the paseo toolchain leaves a real ~/.paseo untouched" {
  render_script '{"toolchains":{"paseo":false}}'
  mkdir -p "$home/.paseo"
  printf 'daemon-keypair\n' >"$home/.paseo/daemon-keypair.json"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the toolchain-off render failed the apply: $output"
  [ -d "$home/.paseo" ] && [ ! -L "$home/.paseo" ] ||
    fail "a toolchain-off host replaced a real dir with a symlink"
  [ ! -e "$home/.local/share/paseo" ] || fail "a toolchain-off host moved state it does not manage"
  [ -z "$output" ] || fail "a toolchain-off host was told about an unmanaged pair: $output"
}

@test "a real ~/.claude dir moves to its XDG path" {
  render_script '{"toolchains":{"claude":true}}'
  mkdir -p "$home/.claude/projects"
  printf '{"permissions":{}}\n' >"$home/.claude/settings.json"
  printf 'one project\n' >"$home/.claude/projects/p.json"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the .claude move failed: $output"
  [[ "$output" == *"Moved $home/.claude to $home/.config/claude"* ]] ||
    fail "the .claude move was not reported: $output"
  assert_file_exists "$home/.config/claude/settings.json"
  # .claude/projects rides in with the move and a nested managed link would
  # replace it, so it must arrive preserved, not under the future link.
  assert_file_exists "$home/.config/claude/projects.pre-chezmoi/p.json"
  [ ! -e "$home/.config/claude/projects" ] ||
    fail "the nested projects dir was left in place for the managed link"
  assert_symlink_resolves "$home/.claude" "$home/.config/claude"
}

@test "a real ~/.npmrc file moves to its XDG path and back-links" {
  render_script
  printf 'registry=https://registry.example.invalid/\n' >"$home/.npmrc"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the .npmrc move failed: $output"
  [ "$(cat "$home/.config/npm/npmrc")" = 'registry=https://registry.example.invalid/' ] ||
    fail "the .npmrc move lost the file's contents"
  assert_symlink_resolves "$home/.npmrc" "$home/.config/npm/npmrc"
}

@test "a real nested skills dir rides in with the .gemini move and is preserved aside" {
  render_script
  mkdir -p "$home/.gemini/config/skills/paseo"
  printf 'paseo skill\n' >"$home/.gemini/config/skills/paseo/SKILL.md"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the preserve run failed: $output"
  [[ "$output" == *"Moved $home/.gemini to $home/.config/gemini"* ]] ||
    fail "the .gemini move was not reported: $output"
  [[ "$output" == *"Preserved $home/.config/gemini/config/skills"* ]] ||
    fail "the skills preservation was not reported: $output"
  [ "$(cat "$home/.config/gemini/config/skills.pre-chezmoi/paseo/SKILL.md")" = 'paseo skill' ] ||
    fail "the preserved skills tree lost content"
  [ ! -e "$home/.config/gemini/config/skills" ] ||
    fail "the script created the managed nested link itself"
}

@test "a second real skills dir goes to an incremented aside name" {
  render_script
  mkdir -p "$home/.gemini/config/skills"
  printf 'first\n' >"$home/.gemini/config/skills/one.md"
  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the first run failed: $output"
  mkdir -p "$home/.config/gemini/config/skills"
  printf 'second\n' >"$home/.config/gemini/config/skills/two.md"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "the second run failed: $output"
  [[ "$output" == *"$home/.config/gemini/config/skills.pre-chezmoi-1"* ]] ||
    fail "the taken aside name was not incremented: $output"
  [ "$(cat "$home/.config/gemini/config/skills.pre-chezmoi-1/two.md")" = second ] ||
    fail "the incremented aside lost content"
}

@test "a dangling managed symlink at a legacy name is a silent no-op" {
  render_script '{"toolchains":{"ai":true}}'
  ln -s .config/runpod "$home/.runpod"

  run env HOME="$home" bash "$script"
  [ "$status" -eq 0 ] || fail "a dangling managed link refused the apply: $output"
  [ -z "$output" ] || fail "the dangling managed link was not silent: $output"
  [ "$(readlink "$home/.runpod")" = ".config/runpod" ] ||
    fail "the managed link text was rewritten"
}

@test "a foreign symlink at a legacy name refuses, naming the link text and the expected path" {
  render_script
  mkdir -p "$home/.config/elsewhere"
  ln -s .config/elsewhere "$home/.gemini"

  run env HOME="$home" bash "$script"
  [ "$status" -ne 0 ] || fail "a foreign link did not stop the apply: $output"
  [[ "$output" == *"symlink to .config/elsewhere"* ]] ||
    fail "the refusal did not name the link text: $output"
  [[ "$output" == *"not to $home/.config/gemini"* ]] ||
    fail "the refusal did not name the expected path: $output"
  [ "$(readlink "$home/.gemini")" = ".config/elsewhere" ] ||
    fail "the refused link was rewritten"
}

@test "every managed symlink in the tree is a migration row, a preserve row, or an exception" {
  rows="$(chezmoi --config "$cfg" --source "$REPO_ROOT" data --format json |
    jq -r '[.xdg_migrations, .xdg_preserve, .symlink_exceptions] | map(keys) | add[]')"
  [ -n "$rows" ] || fail "the xdg_migrations table is missing or empty"
  missing=""
  while IFS= read -r src; do
    rel="${src#"$REPO_ROOT"/home/}"
    IFS='/' read -r -a elements <<<"$rel"
    last=$(( ${#elements[@]} - 1 ))
    target=""
    for i in "${!elements[@]}"; do
      element="${elements[i]#private_}"
      element="${element#exact_}"
      if [ "$i" = "$last" ]; then
        element="${element#symlink_}"
        element="${element%.tmpl}"
      fi
      case "$element" in dot_*) element=".${element#dot_}" ;; esac
      target="$target/$element"
    done
    target="${target#/}"
    printf '%s\n' "$rows" | grep -qxF "$target" ||
      missing="$missing\n    $rel -> $target"
  done < <(find "$REPO_ROOT/home" -name 'symlink_*')
  [ -z "$missing" ] ||
    fail "no xdg_migrations row, xdg_preserve row, or exception for symlink(s):$(printf '%b' "$missing")"
}
