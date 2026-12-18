#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'

# The darwin/fedora/ubuntu before-phase bootstrap and install halves ship as one
# run_onchange script. Chezmoi reruns a run_onchange script when its rendered
# content changes, so the merged script must carry every input either half
# rendered from: repos and tooling for the bootstrap half, package lists for the
# install half. These cases assert that union on the rendered output.

# <distro>|<chezmoi override JSON with one host shape per distro>
merged_hosts() {
  cat <<'JSON'
darwin|{"brew":{"path":"/opt/homebrew/bin/brew"},"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin","macports"]},"home":"/Users/testuser","interactive":true,"restricted":false,"source":"/Users/testuser/.local/share/chezmoi","type":"desktop"},"toolchains":{"ai":false,"kubernetes":false}}
fedora|{"host":{"arch":"arm64","distro":{"family":"linux","id":"fedora","layers":["fedora"]},"interactive":true,"restricted":false,"type":"ephemeral"},"toolchains":{"docker":true,"cloud":true}}
ubuntu|{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]},"interactive":true,"restricted":false,"type":"ephemeral"},"toolchains":{"docker":true,"cloud":true}}
JSON
}

# <bootstrap-half marker>|<install-half marker> per distro
merged_markers() {
  cat <<'MARKERS'
darwin|MACPORTS_VERSION|port -N install
fedora|dnf config-manager addrepo|dnf -y install
ubuntu|app_apt_repo|apt-get install
MARKERS
}

# bats test_tags=slow
@test "the merged bootstrap script carries both halves of every distro" {
  local out="$BATS_TEST_TMPDIR/merged" row name override boot_marker install_marker
  mkdir -p "$out"
  while IFS='|' read -r row; do
    [ -n "$row" ] || continue
    name="${row%%|*}"; override="${row#*|}"
    render_with_data "$REPO_ROOT/home/.chezmoiscripts/os/${name}/run_onchange_before_10_bootstrap.sh.tmpl" \
      "$out/$name.sh" "$override"
    [ "$(head -n 1 "$out/$name.sh")" = '#!/usr/bin/env bash' ] \
      || fail "$name merged script does not start with the shared header"
  done < <(merged_hosts)
  while IFS='|' read -r row; do
    [ -n "$row" ] || continue
    name="$(printf '%s' "$row" | cut -d'|' -f1)"
    boot_marker="$(printf '%s' "$row" | cut -d'|' -f2)"
    install_marker="$(printf '%s' "$row" | cut -d'|' -f3)"
    grep -Fq "$boot_marker" "$out/$name.sh" \
      || fail "$name merged script lost the bootstrap half ('$boot_marker' missing)"
    grep -Fq "$install_marker" "$out/$name.sh" \
      || fail "$name merged script lost the install half ('$install_marker' missing)"
  done < <(merged_markers)
}

# bats test_tags=slow
@test "a bootstrap-only input change re-renders the merged darwin script" {
  local out="$BATS_TEST_TMPDIR/merged-darwin" off on
  mkdir -p "$out"
  # Same host with and without the macports layer: the layer is a bootstrap-half
  # input, so the merged render must appear and disappear with it while the
  # install half's brew bundle stays.
  off='{"brew":{"path":"/opt/homebrew/bin/brew"},"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin"]},"home":"/Users/testuser","interactive":true,"restricted":false,"source":"/Users/testuser/.local/share/chezmoi","type":"desktop"},"toolchains":{"ai":false,"kubernetes":false}}'
  on='{"brew":{"path":"/opt/homebrew/bin/brew"},"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin","macports"]},"home":"/Users/testuser","interactive":true,"restricted":false,"source":"/Users/testuser/.local/share/chezmoi","type":"desktop"},"toolchains":{"ai":false,"kubernetes":false}}'
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/os/darwin/run_onchange_before_10_bootstrap.sh.tmpl" "$out/off.sh" "$off"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/os/darwin/run_onchange_before_10_bootstrap.sh.tmpl" "$out/on.sh" "$on"
  ! grep -q 'MACPORTS_VERSION' "$out/off.sh" \
    || fail "a non-macports darwin host rendered the MacPorts installer"
  grep -Fq 'brew bundle' "$out/off.sh" || fail "a non-macports darwin host lost the brew bundle"
  grep -Fq 'MACPORTS_VERSION' "$out/on.sh" \
    || fail "the macports host lost the MacPorts installer from the merged script"
  grep -Fq 'brew bundle' "$out/on.sh" || fail "the macports host lost the brew bundle"
  if cmp -s "$out/off.sh" "$out/on.sh"; then fail "the macports layer input does not change the merged render"; fi
}
