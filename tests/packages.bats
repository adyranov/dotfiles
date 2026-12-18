#!/usr/bin/env bats
# bats file_tags=suite:packages

load 'helper'

# bats test_tags=slow
@test "mise doctor reports a healthy installation" {
  command -v mise >/dev/null 2>&1 || skip "mise not installed"
  [ -f "$HOME/.config/mise/mise.toml" ] || skip "mise.toml not applied"
  run mise doctor
  [ "$status" -eq 0 ] || fail "mise doctor failed: $output"
}

# bats test_tags=slow
@test "aggregate install smoke: enabled system, mise, and helm packages are runnable" {
  local offenders="" key cmd list_file="$BATS_TEST_TMPDIR/packages.tsv" data_file="$BATS_TEST_TMPDIR/applied-data.json"
  # The walk dereferences host.distro and iterates toolchains: this test smokes
  # the operator's applied machine, so the render carries the applied data.
  if ! applied_data '.' >"$data_file" 2>/dev/null; then
    skip "no applied chezmoi config under \${XDG_CONFIG_HOME:-\$HOME/.config}/chezmoi"
  fi
  chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template \
    --override-data-file "$data_file" >"$list_file" <<'TMPL'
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
    interactive: true
    restricted: false
    corporate_ca: false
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

# bats test_tags=slow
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
  tmpl='{{- $root := dict "host" (dict "distro" (dict "id" "darwin" "family" "darwin" "layers" (list "darwin" "macports")) "arch" "amd64" "interactive" true "restricted" false "type" "desktop" "ai_accounts" (list) "personal_apps" true) "toolchains" (dict) -}}
{{- includeTemplate "base/packages/select" (dict "root" $root "include" (dict "distro" (list "WANT"))) -}}'
  for want in macports:true darwin:true fedora:false; do
    run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template <<<"${tmpl/WANT/${want%%:*}}"
    [ "$status" -eq 0 ] || fail "selector render failed for ${want%%:*}: $output"
    [ "$output" = "${want##*:}" ] || fail "distro ${want%%:*} selected $output, want ${want##*:}"
  done

  # Host data rendered before layers existed carries only the id.
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template <<'TMPL'
{{- $root := dict "host" (dict "distro" (dict "id" "darwin" "family" "darwin") "arch" "amd64" "interactive" true "restricted" false "type" "desktop" "ai_accounts" (list) "personal_apps" true) "toolchains" (dict) -}}
{{- includeTemplate "base/packages/select" (dict "root" $root "include" (dict "distro" (list "darwin"))) -}}
TMPL
  [ "$status" -eq 0 ] || fail "selector render failed without a layers key: $output"
  [ "$output" = "true" ] || fail "a host data map without layers did not match its own id: $output"
}

# The package walk for the control apps and the harnesses, as "id manager package".
walkControlApps() {
  # The purpose-built config keeps the render off the operator's own
  # ~/.config/chezmoi, whose source path makes bare chezmoi read another tree.
  chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --override-data "$1" <<'TMPL'
{{- range $e := includeTemplate "base/packages/walk" (dict "root" .) | mustFromJson -}}
{{- if has $e.id (list "paseo" "bb" "agy" "codex") }}{{ $e.id }} {{ $e.manager }} {{ $e.pkg.package }}
{{ end -}}
{{- end -}}
TMPL
}

# bats test_tags=slow
@test "the control apps have no cask and one mise owner per host" {
  local brewfile cli data expect label out="$BATS_TEST_TMPDIR/control-apps" pair tool want
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  local walk_tmpl="$BATS_TEST_TMPDIR/control-apps-walk.tmpl"
  mkdir -p "$out"
  # One chezmoi render per host shape yields both halves, so each fixture is
  # rendered once: walk rows, a marker line, then the Brewfile.
  cat >"$walk_tmpl" <<'WALK'
{{- range $e := includeTemplate "base/packages/walk" (dict "root" .) | mustFromJson -}}
{{- if has $e.id (list "paseo" "bb" "agy") }}{{ $e.id }} {{ $e.manager }} {{ $e.pkg.package }}
{{ end -}}
{{- end -}}
{{ printf "@@BREWFILE@@\n" -}}
WALK
  # One row per host shape: label | host data | per-tool route. Neither control app
  # has a cask any more, so every row routes both to the npm CLI and a rendered cask
  # would be a second owner.
  while IFS='|' read -r label data expect; do
    [ -n "$label" ] || continue
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --override-data "$data" \
      -f "$walk_tmpl" "$tmpl" |
      awk -v w="$out/walk" -v b="$out/brewfile" '/^@@BREWFILE@@$/ { f = 1; next } { print > (f ? b : w) }'
    for pair in $expect; do
      tool=${pair%%=*}
      want=${pair##*=}
      brewfile=no
      if grep -Fq "cask \"$tool\"" "$out/brewfile"; then brewfile=yes; fi
      cli=no
      if grep -Fq "$tool mise " "$out/walk"; then cli=yes; fi
      if [ "$want" = cask ]; then
        [ "$brewfile" = yes ] || fail "$label leaves $tool to a cask, rendered none"
        [ "$cli" = no ] || fail "$label carries $tool as cask and CLI: $(cat "$out/walk")"
      else
        grep -Fxq "$tool mise $want" "$out/walk" || fail "$label routes $tool as: $(cat "$out/walk")"
        [ "$brewfile" = no ] || fail "$label carries $tool as cask and $want"
      fi
    done
  done <<'CASES'
arm64 interactive macOS|{"host":{"arch":"arm64","interactive":true,"restricted":false,"type":"desktop","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"paseo":true,"bb":true,"agy":true}}|paseo=npm:@getpaseo/cli bb=npm:bb-app
Intel interactive macOS|{"host":{"arch":"amd64","interactive":true,"restricted":false,"type":"desktop","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"paseo":true,"bb":true,"agy":true}}|paseo=npm:@getpaseo/cli bb=npm:bb-app
arm64 headless macOS|{"host":{"arch":"arm64","interactive":false,"restricted":false,"type":"headless","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"paseo":true,"bb":true,"agy":true}}|paseo=npm:@getpaseo/cli bb=npm:bb-app
interactive Linux|{"host":{"arch":"amd64","interactive":true,"restricted":false,"type":"desktop","distro":{"family":"linux","id":"ubuntu"}},"toolchains":{"paseo":true,"bb":true,"agy":true}}|paseo=npm:@getpaseo/cli bb=npm:bb-app
CASES
}

@test "include_any passes when any one group matches and a malformed group fails" {
  local arch group interactive rendered tmpl want
  # bb's whole gate is include_any: headless, or linux, or darwin on amd64.
  tmpl='{{- $root := dict "host" (dict "arch" "ARCH" "interactive" INTERACTIVE "restricted" false "type" "desktop" "distro" (dict "family" "darwin" "id" "darwin")) "toolchains" (dict) -}}
{{- includeTemplate "base/packages/select" (dict "root" $root "exclude" (dict "type" (list "ephemeral")) "include_any" GROUP) -}}'
  group='(list (dict "mode" (list "headless")) (dict "os" (list "darwin") "arch" (list "amd64")))'
  # One row per macOS shape: arch | interactive | selected. The headless group
  # covers the headless row; the amd64 row is the Intel fallback; the cask's own
  # shape must stay unmatched, or the host would carry the cask and the CLI.
  while IFS='|' read -r arch interactive want; do
    [ -n "$arch" ] || continue
    rendered=${tmpl/ARCH/$arch}
    rendered=${rendered/INTERACTIVE/$interactive}
    rendered=${rendered/GROUP/$group}
    run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template <<<"$rendered"
    [ "$status" -eq 0 ] || fail "arch=$arch interactive=$interactive failed the render: $output"
    [ "$output" = "$want" ] || fail "arch=$arch interactive=$interactive selected $output, want $want"
  done <<'CASES'
arm64|true|false
amd64|true|true
arm64|false|true
CASES

  # A group that is not an axis map cannot be evaluated, so the render must fail.
  rendered=${tmpl/ARCH/arm64}
  rendered=${rendered/INTERACTIVE/true}
  rendered=${rendered/GROUP/(list "mode")}
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template <<<"$rendered"
  [ "$status" -ne 0 ] || fail "a non-map include_any group was accepted: $output"
}

# bats test_tags=slow
@test "agy installs from mise on darwin and linux and the antigravity-cli cask is gone" {
  local out="$BATS_TEST_TMPDIR/agy-mise" fam brewfile
  mkdir -p "$out"
  for fam in darwin linux; do
    walkControlApps "{\"host\":{\"arch\":\"amd64\",\"interactive\":true,\"personal_apps\":false,\"restricted\":false,\"type\":\"desktop\",\"distro\":{\"family\":\"$fam\",\"id\":\"$fam\"}},\"toolchains\":{\"agy\":true}}" >"$out/$fam"
    grep -Fq 'agy mise aqua:google-antigravity/antigravity-cli' "$out/$fam" \
      || fail "the agy toolchain renders no aqua package on $fam: $(cat "$out/$fam")"
  done

  # A personal macOS host renders the casks, so it is the one that would show it.
  brewfile="$BATS_TEST_TMPDIR/agy-mise/brewfile"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl" "$brewfile" \
    '{"host":{"arch":"arm64","interactive":true,"personal_apps":true,"restricted":false,"type":"desktop","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"agy":true,"cloud":true}}'
  ! grep -q 'antigravity' "$brewfile" || fail "the antigravity-cli cask still renders: $(cat "$brewfile")"
  grep -Fq 'cask "azure-cli"' "$brewfile" || fail "the fixture host lost its other casks: $(cat "$brewfile")"
}

@test "codex installs from mise aqua on darwin and linux" {
  local out="$BATS_TEST_TMPDIR/codex-mise" fam
  mkdir -p "$out"
  for fam in darwin linux; do
    walkControlApps "{\"host\":{\"arch\":\"amd64\",\"interactive\":true,\"personal_apps\":false,\"restricted\":false,\"type\":\"desktop\",\"distro\":{\"family\":\"$fam\",\"id\":\"$fam\"}},\"toolchains\":{\"codex\":true}}" >"$out/$fam"
    grep -Fq 'codex mise aqua:openai/codex' "$out/$fam" \
      || fail "the codex toolchain renders no aqua package on $fam: $(cat "$out/$fam")"
  done
}

@test "bb's mise entry carries its trust-policy exclusion as a list, not a string" {
  local out="$BATS_TEST_TMPDIR/bb-mise" tmpl="$BATS_TEST_TMPDIR/bb-mise.tmpl"
  mkdir -p "$out"
  cat >"$tmpl" <<'TMPL'
{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "mise" "format" "mise") }}
TMPL
  render_with_data "$tmpl" "$out/tools.toml" \
    '{"host":{"arch":"amd64","interactive":true,"personal_apps":false,"restricted":false,"type":"desktop","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]}},"toolchains":{"bb":true}}' \
    || fail "the mise render failed"
  # The exclusion has to reach mise.toml as a TOML list: a quoted string would not
  # parse, and mise reads it per tool.
  python3 -c '
import sys, tomllib
entry = tomllib.loads("[tools]\n" + open(sys.argv[1]).read())["tools"]["npm:bb-app"]
assert entry["trust_policy_excludes"] == ["*"], entry
' "$out/tools.toml" || fail "bb's mise entry lost its list trust_policy_excludes: $(cat "$out/tools.toml")"
}

# One installer per tool per OS layer: within one resolved set (base, OS family,
# then the distro layers merged by base/packages/walk) no id may appear twice
# and no binary may ship from two ids. A later layer replacing a key's manager
# leaves one entry and passes. The repo .mise.toml is the CI/dev toolchain and
# is not part of the package walk, so it is exempt by design.
package_layer_checker() {
  cat <<'TMPL'
{{- /* Fails when the resolved set carries one tool under two ids or installs
      one binary from two ids. */ -}}
{{- $ids := dict -}}
{{- $bins := dict -}}
{{- range $e := includeTemplate "base/packages/walk" (dict "root" .) | mustFromJson -}}
{{-   if hasKey $ids $e.id }}{{ fail (printf "package %s resolves twice in one layer set" $e.id) }}{{ end -}}
{{-   $pkg := $e.pkg -}}
{{-   $bin := printf "%s" (index $pkg "bin" | default $e.id) -}}
{{-   if hasKey $bins $bin }}{{ fail (printf "binary %s installs from both %s and %s" $bin (index $bins $bin) $e.id) }}{{ end -}}
{{-   $_ := set $ids $e.id true -}}
{{-   $_ := set $bins $bin $e.id -}}
{{- end -}}
ok
TMPL
}

# Every toolchain a profile may enable, as the walk's toolchains override.
# The defaults live in hosts.toml; the walk always adds core itself.
enabled_toolchains() {
  python3 - "$REPO_ROOT/home/.chezmoidata/hosts.toml" <<'PY'
import json, sys, tomllib
defaults = tomllib.load(open(sys.argv[1], "rb"))["defaults"]["toolchains"]
print(json.dumps({name: True for name in defaults}))
PY
}

# One chezmoi checker run per distro layer: a per-file subprocess loop that
# exceeds the fast budget share, so it runs in the full suite only.
# bats test_tags=slow
@test "each OS layer resolves one installer per tool and one owner per binary" {
  local cfg checker enabled layer arch htype override
  command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
  cfg="$(render_config)"
  checker="$BATS_TEST_TMPDIR/checker.tmpl"
  package_layer_checker >"$checker"
  enabled="$(enabled_toolchains)"
  while IFS='|' read -r layer arch htype distro; do
    [ -n "$layer" ] || continue
    override="$(jq -cn --argjson enabled "$enabled" --argjson distro "$distro" --arg arch "$arch" --arg htype "$htype" \
      '{host:{arch:$arch,interactive:true,restricted:false,type:$htype,distro:$distro},toolchains:$enabled}')"
    run chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template --override-data "$override" -f "$checker"
    [ "$status" -eq 0 ] || fail "$layer resolved a duplicate installer: $output"
    [ "$output" = ok ] || fail "$layer resolved no packages at all"
  done <<'CASES'
darwin-arm64|arm64|desktop|{"family":"darwin","id":"darwin","layers":["darwin"]}
darwin-intel|amd64|desktop|{"family":"darwin","id":"macports","layers":["darwin","macports"]}
archlinux|amd64|desktop|{"family":"linux","id":"archlinux","layers":["archlinux"]}
fedora|amd64|desktop|{"family":"linux","id":"fedora","layers":["fedora"]}
ubuntu|amd64|desktop|{"family":"linux","id":"ubuntu","layers":["ubuntu"]}
wsl|amd64|wsl|{"family":"linux","id":"ubuntu","layers":["ubuntu"]}
CASES
}

@test "the layer check fails when one binary installs from two ids" {
  local cfg checker src override
  command -v chezmoi >/dev/null 2>&1 || skip "chezmoi not installed"
  cfg="$(render_config)"
  checker="$BATS_TEST_TMPDIR/checker.tmpl"
  package_layer_checker >"$checker"
  # Inject the duplicate into a throwaway copy of the source: a second id
  # shipping the bat binary beside the base entry.
  src="$BATS_TEST_TMPDIR/dup-source"
  cp -R "$REPO_ROOT/home" "$src"
  python3 - "$src/.chezmoidata/os/ubuntu/packages.toml" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
text = text.replace(
    "[packages.os.ubuntu.core]\n",
    '[packages.os.ubuntu.core]\nbat-clone = { bin = "bat", description = "Deliberate duplicate proving the layer check fails", manager = "system" }\n',
    1,
)
open(path, "w").write(text)
PY
  override='{"host":{"arch":"amd64","interactive":true,"restricted":false,"type":"desktop","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]}},"toolchains":{}}'
  run chezmoi --config "$cfg" --source "$src" execute-template --override-data "$override" -f "$checker"
  [ "$status" -ne 0 ] || fail "the injected duplicate bat binary passed the layer check"
  [[ "$output" == *"bat installs from both"* ]] || fail "the failure did not name the duplicate binary: $output"
}
