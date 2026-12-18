#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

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
