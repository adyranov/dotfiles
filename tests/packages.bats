#!/usr/bin/env bats
# bats file_tags=suite:packages

load 'helper'

@test "mise doctor reports a healthy installation" {
  command -v mise >/dev/null 2>&1 || skip "mise not installed"
  [ -f "$HOME/.config/mise/mise.toml" ] || skip "mise.toml not applied"
  run mise doctor
  [ "$status" -eq 0 ] || fail "mise doctor failed: $output"
}

@test "aggregate install smoke: enabled system, mise, and helm packages are runnable" {
  local offenders="" key cmd list_file="$BATS_TEST_TMPDIR/packages.tsv"
  chezmoi --source "$REPO_ROOT" execute-template >"$list_file" <<'TMPL'
{{- range $entry := includeTemplate "base/packages/walk" (dict "root" .) | mustFromJson -}}
{{-   $pkg := $entry.pkg -}}
{{-   $bin := printf "%s" (index $pkg "bin" | default $entry.id) -}}
{{-   $ver := printf "%s --version" $bin -}}
{{-   if hasKey $pkg "version" -}}{{- $ver = printf "%s" (index $pkg "version") -}}{{- end -}}
{{-   $test := $ver -}}
{{-   if hasKey $pkg "test" -}}
{{-     $raw := index $pkg "test" -}}
{{-     if kindIs "bool" $raw -}}{{- if not $raw -}}{{- $test = "" -}}{{- end -}}{{- else -}}{{- $test = printf "%s" $raw -}}{{- end -}}
{{-   end -}}
{{-   if $test }}
{{ $entry.id }}	{{ $test }}
{{-   end -}}
{{- end -}}
TMPL
  local -a keys=() cmds=() pids=()
  while IFS=$'\t' read -r key cmd; do
    [ -n "$key" ] || continue
    keys+=("$key")
    cmds+=("$cmd")
  done <"$list_file"

  # Run package smoke checks in parallel batches (portable across bash 3.2+; close Bats FD 3)
  local ncpu fail_dir="$BATS_TEST_TMPDIR/pkg-fails"
  mkdir -p "$fail_dir"
  ncpu="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  local idx=0 batch_size=$(( ncpu > 8 ? 8 : (ncpu < 4 ? 4 : ncpu) )) i pid f
  while [ "$idx" -lt "${#keys[@]}" ]; do
    pids=()
    for ((i = 0; i < batch_size && idx < ${#keys[@]}; i++, idx++)); do
      key="${keys[$idx]}"
      cmd="${cmds[$idx]}"
      (
        bash -c "$cmd" >/dev/null 2>&1 </dev/null || printf '%s\n' "$key" >"$fail_dir/$idx"
      ) 3>&- &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do
      wait "$pid" || true
    done
  done

  for f in "$fail_dir"/*; do
    [ -f "$f" ] || continue
    offenders="$offenders $(cat "$f")"
  done
  [ -z "$offenders" ] || fail "packages failed install smoke:$offenders"
}

write_fixture_config() {
  local out="$1" arch="$2" hosttype="$3" layers="$4"
  cat >"$out" <<EOF
# Purpose-built render config: a fixture host, never the applied chezmoi.yaml.
destDir: "$BATS_TEST_TMPDIR/home"
sourceDir: "$REPO_ROOT/home"
data:
  brew:
    path: "/nonexistent/brew"
  gpg:
    encrypt: ""
    sign: ""
  host:
    arch: "$arch"
    distro:
      family: "darwin"
      id: "darwin"
      layers: [$layers]
    home: "$BATS_TEST_TMPDIR/home"
    source: "$REPO_ROOT/home"
    type: "$hosttype"
    ai_accounts: []
    personal_apps: true
    employer_settings: false
    interactive: true
    restricted: false
    corporate_ca: false
    llm_model: ""
  personal:
    email: "fixture@example.com"
    name: "Fixture Test"
    username: "fixture"
  secrets:
    age: false
  toolchains:
    cloud: true
    docker: true
    extra: true
EOF
}

@test "darwin package routing separates Intel MacPorts from ARM Homebrew" {
  local intel arm intel_cfg arm_cfg
  intel="$BATS_TEST_TMPDIR/intel.brew"
  arm="$BATS_TEST_TMPDIR/arm.brew"
  intel_cfg="$BATS_TEST_TMPDIR/intel-chezmoi.yaml"
  arm_cfg="$BATS_TEST_TMPDIR/arm-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"

  # Intel macOS registers with the macports distro: MacPorts is a layer on darwin.
  write_fixture_config "$intel_cfg" amd64 desktop '"darwin", "macports"'
  write_fixture_config "$arm_cfg" arm64 laptop '"darwin"'

  chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    -f "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl" >"$intel"
  grep -Fq 'tap "adyranov/tap"' "$intel" || fail "Intel Brewfile missing adyranov/tap"
  ! grep -Fq 'cask "azure-cli"' "$intel" || fail "Intel Brewfile must not emit arm64-only azure-cli cask"
  ! grep -Fq 'brew "gnupg"' "$intel" || fail "Intel Brewfile must not install the macports CLI set as formulae"

  chezmoi --config "$arm_cfg" --source "$REPO_ROOT" execute-template \
    -f "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl" >"$arm"
  grep -Fq 'cask "azure-cli"' "$arm" || fail "ARM Brewfile missing azure-cli cask"
  grep -Fq 'brew "gnupg"' "$arm" || fail "ARM Brewfile missing the gnupg formula"
}

@test "package selector matches a distro layer as well as the script directory" {
  local tmpl want
  # A distro entry may stack a layer on the OS script directory, so a selector
  # scoped to either one has to match.
  tmpl='{{- $root := dict "host" (dict "distro" (dict "id" "darwin" "family" "darwin" "layers" (list "darwin" "macports")) "arch" "amd64" "interactive" true "restricted" false "type" "desktop" "ai_accounts" (list) "personal_apps" true "employer_settings" false) "toolchains" (dict) -}}
{{- includeTemplate "base/packages/select" (dict "root" $root "include" (dict "distro" (list "WANT"))) -}}'
  for want in macports:true darwin:true fedora:false; do
    run chezmoi --source "$REPO_ROOT" execute-template <<<"${tmpl/WANT/${want%%:*}}"
    [ "$status" -eq 0 ] || fail "selector render failed for ${want%%:*}: $output"
    [ "$output" = "${want##*:}" ] || fail "distro ${want%%:*} selected $output, want ${want##*:}"
  done

  # Host data rendered before layers existed carries only the id.
  run chezmoi --source "$REPO_ROOT" execute-template <<'TMPL'
{{- $root := dict "host" (dict "distro" (dict "id" "darwin" "family" "darwin") "arch" "amd64" "interactive" true "restricted" false "type" "desktop" "ai_accounts" (list) "personal_apps" true "employer_settings" false) "toolchains" (dict) -}}
{{- includeTemplate "base/packages/select" (dict "root" $root "include" (dict "distro" (list "darwin"))) -}}
TMPL
  [ "$status" -eq 0 ] || fail "selector render failed without a layers key: $output"
  [ "$output" = "true" ] || fail "a host data map without layers did not match its own id: $output"
}
