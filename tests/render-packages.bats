#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Package layer renders: Brewfile, apt, macports, distro install scripts and toolchain-gated packages.
# bats test_tags=slow
@test "restricted darwin hosts pin Homebrew casks to ~/Applications and drop the sudo keepalive" {
  local out="$BATS_TEST_TMPDIR/restricted" cfg="$BATS_TEST_TMPDIR/restricted-chezmoi.yaml" on off
  mkdir -p "$out"
  # A fixture darwin host whose .brew.path is a real executable, so the shellenv
  # line renders for both hosts and only the restricted field differs.
  write_fixture_config "$cfg" arm64 '"darwin", "macports"'
  on='{"host":{"restricted":true},"brew":{"path":"/bin/echo"}}'
  off='{"host":{"restricted":false},"brew":{"path":"/bin/echo"}}'
  render() { # $1 template, $2 host override
    chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$2" execute-template -f "$1"
  }

  # exports.sh: only a restricted host moves installed casks out of /Applications.
  render "$REPO_ROOT/home/private_dot_config/exact_shell/exports.sh.tmpl" "$on" >"$out/exports-restricted.sh"
  render "$REPO_ROOT/home/private_dot_config/exact_shell/exports.sh.tmpl" "$off" >"$out/exports-unrestricted.sh"
  grep -Fqx 'export HOMEBREW_CASK_OPTS="--appdir=~/Applications"' "$out/exports-restricted.sh" \
    || fail "a restricted darwin host lost the cask appdir override"
  grep -qx 'shellenv' "$out/exports-unrestricted.sh" \
    || fail "the unrestricted render lost the Homebrew shellenv line"
  ! grep -q 'HOMEBREW_CASK_OPTS' "$out/exports-unrestricted.sh" \
    || fail "an unrestricted darwin host rendered the cask appdir override"

  # The darwin bootstrap/install and OS-defaults scripts elevate only on an
  # unrestricted host; _sudo_keepalive_process_start lives in the helper alone.
  local script name
  for script in \
    home/.chezmoiscripts/os/darwin/run_onchange_before_10_bootstrap.sh.tmpl \
    home/.chezmoiscripts/os/darwin/run_onchange_after_10_configure-darwin.tmpl; do
    name="$(basename "$script")"
    render "$REPO_ROOT/$script" "$off" >"$out/$name.unrestricted"
    render "$REPO_ROOT/$script" "$on" >"$out/$name.restricted"
    grep -q '_sudo_keepalive_process_start' "$out/$name.unrestricted" \
      || fail "$name dropped the sudo keepalive on an unrestricted host"
    ! grep -q '_sudo_keepalive_process_start' "$out/$name.restricted" \
      || fail "$name kept the sudo keepalive on a restricted host"
  done
}

# bats test_tags=slow
@test "a linux-family host keeps agy on and a paseo-or-bb host renders node on" {
  local src rendered
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/agyhost" "$src/.profiles/appsonly"
  printf 'toolchains = ["agy"]\n' >"$src/.profiles/agyhost/profile.toml"
  printf 'toolchains = ["paseo", "bb"]\n' >"$src/.profiles/appsonly/profile.toml"
  # The fixture's copied distro table pins the family to linux on every test host,
  # so agy renders from the linux tarballs rather than a macOS-only install.
  awk '{ if ($1 == "family") print "family = \"linux\""; else print }' \
    "$src/.chezmoidata/distros.toml" >"$src/.chezmoidata/distros.toml.new" \
    && mv "$src/.chezmoidata/distros.toml.new" "$src/.chezmoidata/distros.toml"

  rendered="$(PROFILE=agyhost DOTFILES_MACHINE_ID="unregistered-machine" config_render "$src")" \
    || fail "the agyhost render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.host.distro.family == "linux" and .data.toolchains.agy and .data.toolchains.node
  ' >/dev/null || fail "agy did not survive on a linux-family host: $rendered"

  rendered="$(PROFILE=appsonly DOTFILES_MACHINE_ID="unregistered-machine" config_render "$src")" \
    || fail "the appsonly render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.toolchains.paseo and .data.toolchains.bb
    and (.data.toolchains.ai | not) and .data.toolchains.node
  ' >/dev/null || fail "the app toolchains lost their node implication: $rendered"
}

# bats test_tags=slow
@test "an ephemeral host gets neither control-app package and neither control-app cask" {
  local u_cfg="$BATS_TEST_TMPDIR/apps-linux.yaml" d_cfg="$BATS_TEST_TMPDIR/apps-darwin.yaml"
  local on off
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$u_cfg" amd64 '"ubuntu"' linux ubuntu
  write_fixture_config "$d_cfg" amd64 '"darwin"'
  # Both apps on, both host types: the desktop renders prove the exclusions are
  # what remove the entries, not a missing toolchain or manager.
  on='{"toolchains":{"agy":true,"bb":true,"paseo":true}}'
  off='{"host":{"type":"ephemeral"},"toolchains":{"agy":true,"bb":true,"paseo":true}}'
  walk() { # $1 config, $2 host override
    chezmoi --config "$1" --source "$REPO_ROOT" --override-data "$2" \
      execute-template <<'EOF'
{{ includeTemplate "base/packages/walk" (dict "root" .) }}
EOF
  }
  walk "$u_cfg" "$on" | jq -e '
    ([.[] | select(.id == "paseo")] | length) == 1
    and ([.[] | select(.id == "bb")] | length) == 1' >/dev/null \
    || fail "the desktop host lost a control-app package"
  walk "$u_cfg" "$off" | jq -e '
    [.[] | select(.id == "paseo" or .id == "bb")] | length == 0' >/dev/null \
    || fail "an ephemeral host still gets a control-app package"

  brewfile() { # $1 host override
    chezmoi --config "$d_cfg" --source "$REPO_ROOT" --override-data "$1" \
      execute-template <<'EOF'
{{ includeTemplate "os/darwin/brewfile" . }}
EOF
  }
  ! brewfile "$on" | grep -q '^cask "paseo"' || fail "a desktop host still gets the paseo cask"
  ! brewfile "$off" | grep -q '^cask "paseo"' || fail "an ephemeral host still gets a control-app cask"
}

# bats test_tags=slow
@test "the macports layer replaces the fields and selectors it owns and installs the Intel CLI set" {
  local intel_cfg="$BATS_TEST_TMPDIR/intel-chezmoi.yaml" arm_cfg="$BATS_TEST_TMPDIR/arm-chezmoi.yaml"
  local intel arm brewfile
  mkdir -p "$BATS_TEST_TMPDIR/home"
  # Intel macOS registers with the macports distro: darwin scripts, darwin then
  # macports package layers. Both hosts render from purpose-built fixture configs,
  # so neither the applied chezmoi.yaml nor --override-data merge order can change
  # the answer; the toolchains are stated because ykman lives in `extra`, the
  # docker CLI set lives in `docker` and the azure-cli cask lives in `cloud`.
  write_fixture_config "$intel_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'

  intel="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  # A field the macports layer sets wins over the darwin layer's formula name, and
  # its selector replaces the base entry's linux-only one outright.
  printf '%s' "$intel" | jq -e '
    ([.[] | select(.manager == "macports") | {(.id): .pkg.package}] | add) as $ports
    | ($ports["gnupg"] == "gnupg2" and $ports["openssh-client"] == "openssh +fido2"
      and $ports["pinentry-mac"] == "pinentry-mac" and $ports["ykman"] == "yubikey-manager")
    and ([.[] | select(.id == "azure-cli") | .manager] == ["macports"])' >/dev/null \
    || fail "the macports layer does not replace the fields and selectors it owns: $intel"

  brewfile="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "os/darwin/brewfile" . }}')"
  printf '%s' "$brewfile" | grep -q '^cask "' || fail "the macports cell lost its casks: $brewfile"

  arm="$(chezmoi --config "$arm_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  # Same toolchains as the Intel cell, so "no macports" is not vacuously true.
  printf '%s' "$arm" | jq -e '
    ([.[] | select(.manager == "macports")] | length == 0)
    and ([.[] | select(.id == "ykman" and .manager == "brew")] | length == 1)' >/dev/null \
    || fail "an arm64 macOS host installed macports packages: $arm"
}

# bats test_tags=slow
@test "a tool without a working Intel darwin build falls back to the macports layer" {
  local intel_cfg="$BATS_TEST_TMPDIR/intel.yaml" arm_cfg="$BATS_TEST_TMPDIR/arm.yaml"
  local ports_cfg="$BATS_TEST_TMPDIR/intel-macports.yaml" ubuntu_cfg="$BATS_TEST_TMPDIR/ubuntu.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$intel_cfg" amd64 '"darwin"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'
  write_fixture_config "$ports_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$ubuntu_cfg" amd64 '"ubuntu"' linux ubuntu
  walk() { chezmoi --config "$1" --source "$REPO_ROOT" execute-template <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}'; }

  # delta, atuin and age-plugin-yubikey publish no usable darwin/amd64 asset, so
  # the darwin layer excludes Intel and the macports layer re-enables each as the
  # port; Linux keeps the base entry.
  local id
  for id in git-delta atuin age-plugin-yubikey; do
    walk "$intel_cfg" | jq -e --arg id "$id" 'map(select(.id == $id)) | length == 0' >/dev/null \
      || fail "an unregistered Intel macOS host still asks mise for $id"
    walk "$arm_cfg" | jq -e --arg id "$id" 'map(select(.id == $id and .manager == "mise")) | length == 1' >/dev/null \
      || fail "an arm64 macOS host lost the mise $id"
    walk "$ports_cfg" | jq -e --arg id "$id" 'map(select(.id == $id and .manager == "macports")) | length == 1' >/dev/null \
      || fail "the Intel macports cell lost the $id port"
  done
  walk "$ubuntu_cfg" | jq -e 'map(select(.id == "git-delta" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "a Linux host lost the mise delta"
  walk "$ubuntu_cfg" | jq -e 'map(select(.id == "age-plugin-yubikey")) | length == 0' >/dev/null \
    || fail "a Linux host gained an age-plugin-yubikey entry"
}

# bats test_tags=slow
@test "each distro resolves to one whitelisted script directory with one merged install script" {
  local out="$BATS_TEST_TMPDIR/os-scripts" spec name scripts family layers override installer
  mkdir -p "$out"
  # <name>:<scripts dir>. The macports host keeps the darwin scripts because
  # hosts.toml resolves `scripts = "darwin"` and stacks its package layer on top.
  for spec in darwin:darwin macports:darwin ubuntu:ubuntu fedora:fedora archlinux:archlinux; do
    name="${spec%%:*}"
    scripts="${spec##*:}"
    family="darwin"
    case "$name" in
      darwin) layers='"darwin"'; installer='brew bundle' ;;
      macports) layers='"darwin", "macports"'; installer='port -N install' ;;
      ubuntu) family="linux"; layers='"ubuntu"'; installer='apt-get install' ;;
      fedora) family="linux"; layers='"fedora"'; installer='dnf -y install' ;;
      archlinux) family="linux"; layers='"archlinux"'; installer='pacman -Syu' ;;
    esac

    # Exactly one whitelisted OS script directory per host, and it is the resolved one.
    # The render helper runs on an empty config, so the fixture carries every key the
    # ignore template and the install script read plain.
    override="$(jq -cn --arg family "$family" --arg id "$scripts" --argjson layers "[$layers]" '
      {
        brew: {path: "/opt/homebrew/bin/brew"},
        host: {
          arch: "arm64",
          distro: {family: $family, id: $id, layers: $layers},
          home: "/Users/testuser",
          interactive: false,
          restricted: false,
          source: "/Users/testuser/.local/share/chezmoi",
          type: "desktop"
        },
        secrets: {age: true},
        toolchains: {ai: false, kubernetes: false}
      }')"
    render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$out/$name.ignore" "$override"
    [ "$(grep -c '^!\.chezmoiscripts/os/' "$out/$name.ignore")" -eq 1 ] \
      || fail "$name whitelists more than one OS script directory: $(grep '^!\.chezmoiscripts/os/' "$out/$name.ignore")"
    grep -qxF "!.chezmoiscripts/os/$scripts/**" "$out/$name.ignore" \
      || fail "$name does not whitelist its own scripts directory: $(cat "$out/$name.ignore")"

    # The bootstrap and install halves ship as one before-phase script; archlinux
    # has no bootstrap phase at all, so its single script keeps the install name.
    local want_script
    [ "$name" = archlinux ] && want_script="run_onchange_before_20_install.sh.tmpl" \
      || want_script="run_onchange_before_10_bootstrap.sh.tmpl"
    [ "$(find "$REPO_ROOT/home/.chezmoiscripts/os/$scripts" -name 'run_onchange_before_*.sh.tmpl' | wc -l | tr -d ' ')" -eq 1 ] \
      || fail "$scripts ships more than one before-phase script"
    if [ "$name" = archlinux ]; then
      [ ! -f "$REPO_ROOT/home/.chezmoiscripts/os/$scripts/run_onchange_before_10_bootstrap.sh.tmpl" ] \
        || fail "archlinux gained a bootstrap script"
    else
      [ ! -f "$REPO_ROOT/home/.chezmoiscripts/os/$scripts/run_onchange_before_20_install.sh.tmpl" ] \
        || fail "$scripts kept a separate install script instead of merging the halves"
    fi

    # Each distro renders its own body behind the shared header, and only the
    # macports host carries the MacPorts installer.
    render_with_data "$REPO_ROOT/home/.chezmoiscripts/os/$scripts/$want_script" \
      "$out/$name-before.sh" "$override" \
      || fail "$name before script failed to render"
    [ "$(head -n 1 "$out/$name-before.sh")" = '#!/usr/bin/env bash' ] \
      || fail "$name before script does not start with the shared header"
    # The body is the distro's own installer, not a line count: the shared header
    # and the darwin brewfile alone would satisfy a size check with no install in it.
    grep -Fq "$installer" "$out/$name-before.sh" \
      || fail "$name before script does not run '$installer': $(cat "$out/$name-before.sh")"
    [ "$(grep -c . "$out/$name-before.sh")" -gt 3 ] || fail "$name before script has no body"
    if [ "$name" = macports ]; then
      grep -Fq 'MACPORTS_VERSION' "$out/$name-before.sh" || fail "the macports host lost the MacPorts installer"
    else
      ! grep -q 'MACPORTS_VERSION' "$out/$name-before.sh" || fail "a non-macports host rendered the MacPorts installer"
    fi
  done
}

# bats test_tags=slow
@test "the personal apps layer joins the Brewfile only on a host that installs it" {
  local out="$BATS_TEST_TMPDIR/brewfile-personal" flag
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  mkdir -p "$out"
  # The darwin casks are selected by arch and toolchain, and CI applies core only,
  # so the fixture states the cloud toolchain azure-cli is gated on.
  for flag in true false; do
    render_with_data "$tmpl" "$out/$flag" \
      "{\"host\":{\"arch\":\"arm64\",\"interactive\":true,\"personal_apps\":$flag,\"restricted\":false,\"type\":\"desktop\",\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"}},\"toolchains\":{\"cloud\":true}}"
  done

  grep -Fq 'cask "azure-cli"' "$out/true" || fail "a personal host lost the darwin casks: $(cat "$out/true")"
  grep -Fq 'cask "ghostty"' "$out/true" || fail "a personal host lost its personal casks: $(cat "$out/true")"
  grep -Fq 'mas "Amphetamine", id: 937984704' "$out/true" || fail "a personal host lost its App Store apps: $(cat "$out/true")"
  grep -Fq 'cask "azure-cli"' "$out/false" || fail "an employer host lost the darwin casks: $(cat "$out/false")"
  ! grep -q 'cask "ghostty"' "$out/false" || fail "an employer host installed the personal casks"
  ! grep -q '^mas ' "$out/false" || fail "an employer host installed App Store apps: $(cat "$out/false")"
}

# bats test_tags=slow
@test "the Ubuntu apt repos pin their arch so 26.04 never asks for an amd64v3 index" {
  local arch out_file out git_core docker
  # 26.04 asks apt for an x86-64-v3 index the git-core PPA does not publish and
  # aborts on that 404, so both repo lines pin an arch; git-core is amd64-only
  # because it is an x86 PPA an arm host must not ask for.
  for arch in amd64 arm64; do
    out_file="$BATS_TEST_TMPDIR/ubuntu-$arch.sh"
    render_with_data "$REPO_ROOT/home/.chezmoiscripts/os/ubuntu/run_onchange_before_10_bootstrap.sh.tmpl" \
      "$out_file" "{\"host\":{\"arch\":\"$arch\",\"distro\":{\"family\":\"linux\",\"id\":\"ubuntu\",\"layers\":[\"ubuntu\"]},\"interactive\":true,\"restricted\":false,\"type\":\"ephemeral\"},\"toolchains\":{\"docker\":true}}"
    out="$(cat "$out_file")"
    git_core="$(printf '%s\n' "$out" | grep 'ppa.launchpadcontent.net/git-core' || true)"
    docker="$(printf '%s\n' "$out" | grep 'download.docker.com/linux/ubuntu' || true)"
    [ -n "$git_core" ] && [ -n "$docker" ] || fail "the Ubuntu bootstrap lost a repo on $arch: $out"
    [[ "$git_core" == *'deb [arch=amd64] '* ]] || fail "the git-core PPA is not pinned to amd64 on $arch: $git_core"
    [[ "$docker" == *'deb [arch='* ]] || fail "the Docker repo carries no arch pin on $arch: $docker"
  done
}

# Tool configs follow their toolchain flag: Claude's gopls plugin in both the
# settings and the DCG manifest, and Colima's kubernetes runtime settings.
# bats test_tags=slow
@test "the Claude gopls plugin and Colima follow their toolchains" {
  local out="$BATS_TEST_TMPDIR/toolchain-gated" flag
  local colima="$REPO_ROOT/home/private_dot_config/exact_colima/exact__templates/default.yaml.tmpl"
  mkdir -p "$out"

  for flag in true false; do
    render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json" "$out/settings-$flag.json" "{\"toolchains\":{\"golang\":$flag}}"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/manifest-$flag.json" "{\"toolchains\":{\"golang\":$flag}}"
    if [ "$flag" = true ]; then
      jq -e '.enabledPlugins["gopls-lsp@claude-plugins-official"] == true' "$out/settings-$flag.json" >/dev/null \
        || fail "the gopls plugin is not enabled on a golang host"
      jq -e '.enabledPlugins["gopls-lsp@claude-plugins-official"] == true' "$out/manifest-$flag.json" >/dev/null \
        || fail "the DCG manifest disagrees with the settings about gopls"
    else
      jq -e '.enabledPlugins | has("gopls-lsp@claude-plugins-official") | not' "$out/settings-$flag.json" >/dev/null \
        || fail "the gopls plugin is enabled without the golang toolchain"
      jq -e '.enabledPlugins | has("gopls-lsp@claude-plugins-official") | not' "$out/manifest-$flag.json" >/dev/null \
        || fail "the DCG manifest enabled gopls without the golang toolchain"
    fi
  done

  render_with_data "$colima" "$out/on.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":true}}'
  yq -o=json "$out/on.yaml" | jq -e '.kubernetes.enabled == true and (.kubernetes.k3sArgs | length == 0)
    and .rosetta == true and .vmType == "vz"' >/dev/null || fail "a kubernetes host lost its k3s or vm settings"
  render_with_data "$colima" "$out/off.yaml" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":false}}'
  yq -o=json "$out/off.yaml" | jq -e '.kubernetes.enabled == false and .rosetta == false' >/dev/null \
    || fail "a host without the kubernetes toolchain enabled k3s"
  # A non-darwin host renders nothing: colima is a macOS runtime, and the ignore
  # file drops the whole directory there, so a lone trailing newline is fine.
  render_with_data "$colima" "$out/linux.yaml" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"}},"toolchains":{"kubernetes":false}}'
  ! grep -q . "$out/linux.yaml" || fail "a Linux host rendered a colima template: $(cat "$out/linux.yaml")"
}

# The Rust LSP follows its toolchain like gopls follows golang, and the local
# GGUF server only reaches a persistent llama.cpp host.
# bats test_tags=slow
@test "rust-analyzer and its Claude plugin follow the rust toolchain, and llamacpp only a persistent llama.cpp host" {
  local cfg="$BATS_TEST_TMPDIR/rustgate-chezmoi.yaml" darwin_cfg="$BATS_TEST_TMPDIR/rustgate-darwin-chezmoi.yaml"
  local intel_cfg="$BATS_TEST_TMPDIR/rustgate-intel-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$cfg" amd64 '"ubuntu"' linux ubuntu
  write_fixture_config "$darwin_cfg" arm64 '"darwin"'
  write_fixture_config "$intel_cfg" amd64 '"darwin"'
  walk() { # $1 config, $2 host override
    chezmoi --config "$1" --source "$REPO_ROOT" --override-data "$2" \
      execute-template <<'EOF'
{{ includeTemplate "base/packages/walk" (dict "root" .) }}
EOF
  }
  local count
  count="$(walk "$cfg" '{"toolchains":{"ai":true,"rust":true}}' | jq '[.[] | select(.id == "rust-analyzer")] | length')"
  [ "$count" = 1 ] || fail "a rust host lost the rust-analyzer package"
  count="$(walk "$cfg" '{"toolchains":{"ai":true,"rust":false}}' | jq '[.[] | select(.id == "rust-analyzer")] | length')"
  [ "$count" = 0 ] || fail "a host without the rust toolchain still gets rust-analyzer"
  local managers
  managers="$(walk "$cfg" '{"toolchains":{"ai":true}}' | jq -c '[.[] | select(.id == "llamacpp") | .manager]')"
  [ "$managers" = '["mise"]' ] || fail "a persistent linux host lost llamacpp from mise: $managers"
  managers="$(walk "$intel_cfg" '{"toolchains":{"ai":true}}' | jq -c '[.[] | select(.id == "llamacpp") | .manager]')"
  [ "$managers" = '["brew"]' ] || fail "an Intel macOS host lost llamacpp from brew: $managers"
  count="$(walk "$darwin_cfg" '{"toolchains":{"ai":true}}' | jq '[.[] | select(.id == "llamacpp")] | length')"
  [ "$count" = 0 ] || fail "an Apple Silicon host still gets llamacpp (oMLX serves it)"
  local c
  for c in "$cfg" "$intel_cfg"; do
    count="$(walk "$c" '{"host":{"type":"ephemeral"},"toolchains":{"ai":true}}' | jq '[.[] | select(.id == "llamacpp")] | length')"
    [ "$count" = 0 ] || fail "an ephemeral host still gets llamacpp ($c)"
  done

  local out="$BATS_TEST_TMPDIR/rustgate-settings" flag
  mkdir -p "$out"
  for flag in true false; do
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$out/settings-$flag.json" \
      "{\"toolchains\":{\"claude\":true,\"rust\":$flag}}"
    if [ "$flag" = true ]; then
      jq -e '.enabledPlugins["rust-analyzer-lsp@claude-plugins-official"] == true' "$out/settings-$flag.json" >/dev/null \
        || fail "the rust-analyzer plugin is not enabled on a rust host"
    else
      jq -e '.enabledPlugins | has("rust-analyzer-lsp@claude-plugins-official") | not' "$out/settings-$flag.json" >/dev/null \
        || fail "the rust-analyzer plugin is enabled without the rust toolchain"
    fi
  done
}

# bats test_tags=slow
@test "the corporate CA bundle, the Java trust and the Colima CA provision render only on a flagged host" {
  local out="$BATS_TEST_TMPDIR/ca" flag
  local script="$REPO_ROOT/home/.chezmoiscripts/os/darwin/run_onchange_after_15_setup-ca-bundle.sh.tmpl"
  local exports="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ca-bundle.sh.tmpl"
  local colima="$REPO_ROOT/home/private_dot_config/exact_colima/exact__templates/default.yaml.tmpl"
  mkdir -p "$out"

  for flag in true false; do
    render_with_data "$script" "$out/bundle-$flag.sh" "{\"host\":{\"corporate_ca\":$flag,\"home\":\"/Users/testuser\"}}"
    render_with_data "$exports" "$out/exports-$flag.sh" "{\"host\":{\"corporate_ca\":$flag}}"
  done

  grep -q 'ca-bundle.pem' "$out/bundle-true.sh" && grep -q 'trust-settings-export' "$out/bundle-true.sh" \
    || fail "a flagged host must keep building the bundle from the system keychains with the distrust filter"
  grep -q 'KeychainStore-ROOT' "$out/exports-true.sh" || fail "a flagged host must point the JVM at the keychain"
  grep -q 'trustStore=NONE' "$out/exports-true.sh" || fail "a flagged host must not point the JVM at a PEM truststore"
  grep -q 'SSL_CERT_FILE' "$out/exports-true.sh" || fail "a flagged host must export the TLS variables"
  render_with_data "$colima" "$out/colima-true.yaml" '{"host":{"arch":"arm64","corporate_ca":true,"home":"/Users/testuser","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":false}}'
  grep -q 'ca-bundle.pem' "$out/colima-true.yaml" || fail "a flagged host must provision the CA bundle into the Colima VM"

  [ ! -s "$out/exports-false.sh" ] || fail "an unflagged host must export nothing: $(cat "$out/exports-false.sh")"
  ! grep -q 'ca-bundle.pem' "$out/bundle-false.sh" || fail "an unflagged host must not build a bundle"
  grep -q 'exit 0' "$out/bundle-false.sh" || fail "an unflagged host must still render a valid no-op script"
  render_with_data "$colima" "$out/colima-false.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":false}}'
  ! grep -q 'provision' "$out/colima-false.yaml" || fail "an unflagged host must not provision a CA bundle into the VM"
}

# bats test_tags=slow
@test "release quarantine covers mise resolution, npm, and pi package installs and self-update" {
  local out="$BATS_TEST_TMPDIR/quarantine" cooldown
  mkdir -p "$out"
  # The cooldown is data, not a literal: one value feeds mise, npm and pi.
  cooldown="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["supply_chain"]["release_cooldown_days"])' "$REPO_ROOT/home/.chezmoidata/supply-chain.toml")"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_mise/mise.toml.tmpl" "$out/mise.toml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"home":"/home/testuser","interactive":true,"restricted":false,"source":"/home/testuser/dotfiles/home","type":"desktop"},"toolchains":{"ai":false,"kubernetes":false}}'
  python3 -c 'import sys, tomllib; s = tomllib.load(open(sys.argv[1], "rb"))["settings"]; assert s["minimum_release_age"] == sys.argv[2] + "d", s' "$out/mise.toml" "$cooldown"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_npm/private_npmrc.tmpl" "$out/npmrc"
  grep -Fqx "min-release-age=$cooldown" "$out/npmrc" || fail "npmrc does not take the cooldown from the supply-chain data: $(cat "$out/npmrc")"

  # Exact pins skip the mise cutoff, so pi's self-update must name the tool spec
  # for age-filtered resolution, never the {version}/{installSpec} placeholders.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" "$out/pi.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e --arg rate "--min-release-age=$cooldown" '
    (.npmCommand[-1] == $rate)
    and (.npmCommand[-2] == "npm")
    and (.selfUpdateCommand[0] == "mise")
    and (.selfUpdateCommand | index("npm:{packageName}") != null)
    and ((.selfUpdateCommand | join(" ") | test("\\{(version|installSpec)\\}")) | not)
  ' "$out/pi.json" >/dev/null || fail "the pi release-quarantine settings are wrong"
}
