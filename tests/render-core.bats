#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Template rendering: the config, profiles, hosts, distros, ignore/secrets, the OS matrix and repo hygiene.
# bats test_tags=slow
@test "all .chezmoidata TOML files parse cleanly with no template directives" {
  local f
  while IFS= read -r f; do
    ! grep -Fq '{{' "$f" || fail "template directive found in static data: $f"
    python3 -c 'import tomllib, sys; tomllib.load(open(sys.argv[1], "rb"))' "$f" || fail "invalid TOML: $f"
  done < <(find "$REPO_ROOT/home/.chezmoidata" -name '*.toml' | sort)
}

@test "home holds no reference to a removed selector" {
  local hits
  # A selector that profiles replaced must not linger as a second source of truth.
  hits="$(grep -rnE 'employer_settings|AI_ACCOUNTS|PERSONAL_APPS|TOOLCHAINS=' "$REPO_ROOT/home" || true)"
  [ -z "$hits" ] || fail "a removed selector is still referenced: $(printf '%s\n' "$hits" | head -3)"
}

@test "every test chezmoi invocation names a config file" {
  local hits
  # A call without --config reads the operator's ~/.config/chezmoi, runs its hooks
  # and fetches its externals, so the suite would stop being about this source tree.
  hits="$(chezmoi_calls "$REPO_ROOT"/tests/*.bats "$REPO_ROOT"/tests/*.bash \
    | grep -v -- '--config[= ]' || true)"
  [ -z "$hits" ] || fail "a chezmoi invocation carries no --config: $hits"
}

@test "the chezmoi-call guard catches nested invocations and exempts --config" {
  local f="$BATS_TEST_TMPDIR/guard-forms" cz=chezmoi bt='`' hits s
  # The samples are assembled from $cz and $bt so this file's own lines stay
  # guard-clean: the guard scans every line of every suite file, this one
  # included. They go through the same --config exclusion the guard test uses.
  printf '%s\n' \
    "out=\$($cz data)" \
    "\$($cz data)" \
    "out=$bt$cz data$bt" \
    "$bt$cz data$bt" \
    "run bash -c '$cz data'" \
    "run sh -c '$cz data'" \
    "out=\$($cz --config c data)" \
    "out=$bt$cz --config c data$bt" \
    "run bash -c '$cz --config c data'" \
    "run sh -c '$cz --config c data'" \
    >"$f"
  hits="$(chezmoi_calls "$f" | grep -v -- '--config[= ]' || true)"
  for s in "out=\$($cz data)" "\$($cz data)" "out=$bt$cz data$bt" "$bt$cz data$bt" \
    "run bash -c '$cz data'" "run sh -c '$cz data'"; do
    printf '%s\n' "$hits" | grep -qF -- "$s" || fail "the guard did not flag: $s"
  done
  for s in "out=\$($cz --config c data)" "out=$bt$cz --config c data$bt" \
    "run bash -c '$cz --config c data'" "run sh -c '$cz --config c data'"; do
    ! printf '%s\n' "$hits" | grep -qF -- "$s" || fail "the guard flagged an exempted call: $s"
  done
}

@test "chezmoi config template renders cleanly non-interactively" {
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null
  [ "$status" -eq 0 ] || fail "config template failed: $output"
  printf '%s\n' "$output" | sed -n '/^hooks:/,$p' | yq -e '.data.host.distro.id and .data.toolchains' >/dev/null \
    || fail "the rendered chezmoi.yaml failed YAML validation"
}

@test "the config-template lint hook ignores the operator's chezmoi config" {
  local entry xdg
  # The entry is read from the hook definition so the test tracks the real command.
  entry="$(yq -r '.repos[] | select(.repo == "local") | .hooks[] | select(.id == "chezmoi-init-template") | .entry' "$REPO_ROOT/.pre-commit-config.yaml")"
  [ -n "$entry" ] || fail "the chezmoi-init-template hook entry was not found"
  # A poisoned operator config: were the hook to read it, its failing
  # read-source-state pre hook would fail the render.
  xdg="$BATS_TEST_TMPDIR/xdg"
  mkdir -p "$xdg/chezmoi"
  printf 'hooks:\n  read-source-state:\n    pre:\n      command: "false"\n' | tee "$xdg/chezmoi/chezmoi.yaml" >/dev/null
  run env XDG_CONFIG_HOME="$xdg" bash -c "cd \"$REPO_ROOT\" && $entry"
  [ "$status" -eq 0 ] || fail "the hook entry read the poisoned operator config: $output"
}

@test "the commit-msg hook rejects AI attribution lines and keeps human co-authors" {
  local entry msg
  entry="$(yq -r '.repos[] | select(.repo == "local") | .hooks[] | select(.id == "no-ai-attribution") | .entry' "$REPO_ROOT/.pre-commit-config.yaml")"
  [ -n "$entry" ] || fail "the no-ai-attribution hook entry was not found"
  msg="$BATS_TEST_TMPDIR/msg"
  for bad in 'Co-Authored-By: Claude <noreply@anthropic.com>' 'co-authored-by: Codex <codex@openai.com>' \
    'Co-authored-by: Gemini <gemini@google.com>' '🤖 Generated with [Claude Code](https://claude.com/claude-code)'; do
    printf 'fix: x\n\nbody\n\n%s\n' "$bad" | tee "$msg" >/dev/null
    run bash -c "$entry \"\$1\"" _ "$msg"
    [ "$status" -ne 0 ] || fail "the hook accepted: $bad"
  done
  printf 'fix: x\n\nMentions claude in the body.\n\nCo-authored-by: Jane Doe <jane@users.noreply.github.com>\n' | tee "$msg" >/dev/null
  run bash -c "$entry \"\$1\"" _ "$msg"
  [ "$status" -eq 0 ] || fail "the hook rejected a human co-author: $output"
}

@test "host type comes from the container and WSL facts, and is one of the three kinds" {
  # Whole-host data is the only observability for chassis detection, so the entry
  # point is asserted: a free-float render still classifies this host.
  local rendered type
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)" || fail "the config render failed"
  printf '%s\n' "$rendered" | yq -e '.data.host.type | test("^(ephemeral|wsl|desktop)$")' >/dev/null \
    || fail "host.type must be one of ephemeral, wsl, desktop: $rendered"

  # WSL facts arrive through the environment, so the same entry point shows that
  # they move the type off desktop.
  rendered="$(WSL_DISTRO_NAME="Ubuntu" DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
    || fail "the config render with WSL facts failed"
  type="$(printf '%s\n' "$rendered" | yq -r '.data.host.type')"
  [ "$type" != "desktop" ] || fail "WSL facts rendered a desktop host"
}

@test "the shared container-detect source classifies container and WSL facts" {
  # The one source both consumers render: the config template runs it through
  # sh -c and the launcher includes it, so its verdicts are asserted here once.
  local detect="$REPO_ROOT/home/.chezmoitemplates/base/helpers/container-detect"
  local root report

  # A dockerenv root is a container even under WSL facts.
  root="$BATS_TEST_TMPDIR/docker"
  mkdir -p "$root"
  touch "$root/.dockerenv"
  report="$(env AGENT_HOST_ROOT="$root" WSL_DISTRO_NAME=Ubuntu sh -c '. "$1"; agent_container_report' _ "$detect")"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_CONTAINER=true' || fail "a dockerenv root was not a container: $report"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_WSL=true' || fail "WSL facts were not reported: $report"

  # Stub uname so non-WSL assertions stay isolated on WSL hosts (where uname -r
  # carries Microsoft).
  local stub_bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub_bin"
  printf '#!/usr/bin/env sh\ncase "${1:-}" in\n  -s) printf "Linux\\n" ;;\n  -r) printf "6.8.0-generic\\n" ;;\n  *) printf "Linux\\n" ;;\nesac\n' >"$stub_bin/uname"
  chmod +x "$stub_bin/uname"

  # A clean root is neither.
  root="$BATS_TEST_TMPDIR/clean"
  mkdir -p "$root"
  report="$(env -u WSL_DISTRO_NAME -u WSL_INTEROP PATH="$stub_bin:$PATH" AGENT_HOST_ROOT="$root" sh -c '. "$1"; agent_container_report' _ "$detect")"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_CONTAINER=false' || fail "a clean root was a container: $report"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_WSL=false' || fail "a clean root was WSL: $report"

  # Container-ish cgroup markers plus WSL facts cancel: WSL persists, only an
  # explicit marker still marks a container.
  root="$BATS_TEST_TMPDIR/wsl"
  mkdir -p "$root/proc/1"
  printf '0::/docker\n' >"$root/proc/1/cgroup"
  report="$(env AGENT_HOST_ROOT="$root" WSL_DISTRO_NAME=Ubuntu sh -c '. "$1"; agent_container_report' _ "$detect")"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_CONTAINER=false' || fail "WSL did not cancel the cgroup match: $report"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_WSL=true' || fail "WSL facts were not reported: $report"

  # The same markers without WSL facts are a container.
  report="$(env -u WSL_DISTRO_NAME -u WSL_INTEROP PATH="$stub_bin:$PATH" AGENT_HOST_ROOT="$root" sh -c '. "$1"; agent_container_report' _ "$detect")"
  printf '%s\n' "$report" | grep -Fqx 'AGENT_CONTAINER=true' || fail "a cgroup match without WSL was not a container: $report"
}

@test "host key is a stable 16-hex hash of the machine id" {
  local first second other none
  first="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  second="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  other="$(DOTFILES_MACHINE_ID="another-machine" host_key)"
  none="$(DOTFILES_MACHINE_ID= host_key)"
  [[ "$first" =~ ^[0-9a-f]{16}$ ]] || fail "host key is not 16 hex characters: '$first'"
  [ "$first" = "$second" ] || fail "host key is not stable: $first != $second"
  [ "$first" != "$other" ] || fail "two machine ids hash to the same key"
  [ -z "$none" ] || fail "an empty machine id must leave the host key empty, got '$none'"
}

@test "the host-id task prints an entry a machine can be registered with" {
  local entry profile
  # The task calls chezmoi without --config, so the environment must not steer
  # it: CHEZMOI_CONFIG_FILE (set inside a chezmoi shell) or XDG_CONFIG_HOME
  # would load the operator's applied config, whose read-source-state hook
  # runs the main checkout's scripts, which the agent sandbox denies.
  local conf_home="$BATS_TEST_TMPDIR/host-id-home"
  mkdir -p "$conf_home/config"
  host_id() {
    env -u CHEZMOI_CONFIG_FILE HOME="$conf_home" XDG_CONFIG_HOME="$conf_home/config" \
      DOTFILES_MACHINE_ID="fixture-machine" PROFILE="$1" bash "$REPO_ROOT/.mise/tasks/host-id"
  }
  entry="$(host_id birch)" || fail "the host-id task failed"
  # The entry is what the user pastes into hosts.toml: it must parse as TOML,
  # hold the two fields a machine entry holds, and name a profile that resolves.
  profile="$(printf '%s\n' "$entry" | sed -n '/^\[hosts\./,$p' | python3 -c '
import sys, tomllib
hosts = tomllib.loads(sys.stdin.read())["hosts"]
assert len(hosts) == 1, hosts
key, entry = next(iter(hosts.items()))
assert sorted(entry) == ["label", "profile"], entry
assert len(key) == 16, key
print(entry["profile"])')" || fail "the printed entry is not a hosts.toml entry: $entry"
  [ "$profile" = "birch" ] || fail "the printed entry ignored PROFILE: $entry"
  [ -f "$REPO_ROOT/home/.profiles/$profile/profile.toml" ] \
    || fail "the printed entry names a profile that does not exist: $profile"

  # A name with no profile folder still registers a machine that resolves.
  entry="$(host_id nope)" || fail "the host-id task failed on an unknown profile"
  printf '%s\n' "$entry" | grep -Fqx 'profile = "minimal"' \
    || fail "an unknown profile printed no resolvable entry: $entry"
}

# bats test_tags=slow
@test "the registration helper writes an entry that parses as TOML" {
  local src
  src="$(registered_src)"
  python3 - "$src/.chezmoidata/hosts.toml" <<'PY' || fail "the helper's default entry is not valid TOML"
import sys, tomllib
hosts = tomllib.load(open(sys.argv[1], "rb"))["hosts"]
entry = list(hosts.values())[-1]
assert entry["profile"] == "minimal", entry
PY
}

@test "a profile's [env] table reaches the export file through the rendered config" {
  local out="$BATS_TEST_TMPDIR/profile-env" rendered
  local env="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/profile.sh.tmpl"
  mkdir -p "$out"
  # The config chezmoi writes for the work profile has to carry its [env] table:
  # the export file reads it from there and nowhere else.
  rendered="$(PROFILE=birch DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
    || fail "the birch config render failed"
  # The pre hook installs a distro's tooling; rendering needs none of it.
  printf '%s\n' "$rendered" | yq 'del(.hooks)' >"$out/chezmoi.yaml"
  chezmoi --config "$out/chezmoi.yaml" --source "$REPO_ROOT" execute-template -f "$env" >"$out/profile.sh" \
    || fail "the export file failed to render from the rendered config"
  # Values are double-quoted so a value with spaces survives, and `$VAR` still expands
  # at source time because double quotes allow expansion.
  grep -Fqx 'export GOPROXY="direct"' "$out/profile.sh" \
    || fail "the rendered config dropped the profile's [env] table: $(cat "$out/profile.sh")"
}

@test "a registered machine's entry picks its profile with no prompt" {
  local src rendered want
  src="$(registered_src '"birch"')"
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" || fail "the registered render failed"
  # The shipped profile is the source of truth: its values are what must render.
  want="$(python3 -c '
import sys, tomllib
p = tomllib.load(open(sys.argv[1], "rb"))
print("birch", "true", str(p["corporate_ca"]).lower(), ",".join(p["ai_accounts"]), p["identity"]["name"])' \
    "$REPO_ROOT/home/.profiles/birch/profile.toml")"
  [ "$(printf '%s\n' "$rendered" | yq -r '[.data.profile.name, .data.secrets.age, .data.host.corporate_ca,
    (.data.host.ai_accounts | join(",")), .data.personal.name] | join(" ")')" = "$want" ] \
    || fail "the registered machine did not take the birch profile, want '$want': $rendered"
}

@test "a profile's omitted fields render neutral and its flags and toolchain list are honoured" {
  local src rendered
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/sparse" "$src/.profiles/tight"
  printf 'toolchains = ["ai", "kubernetes"]\n' >"$src/.profiles/sparse/profile.toml"
  printf 'restricted = true\n' >"$src/.profiles/tight/profile.toml"

  # Omitted: no accounts, no app switches, no CA, not restricted; ai pulls node
  # and python in.
  rendered="$(PROFILE=sparse DOTFILES_MACHINE_ID="unregistered-machine" config_render "$src")" \
    || fail "the sparse profile render failed"
  printf '%s\n' "$rendered" | yq -e '
    (.data.host.ai_accounts | length) == 0
    and .data.host.personal_apps == false
    and .data.host.corporate_ca == false
    and .data.host.restricted == false
    and ([.data.toolchains | to_entries[] | select(.value) | .key] | sort | join(","))
      == "ai,docker,kubernetes,node,python"
  ' >/dev/null || fail "a profile without those fields must render the neutral values: $rendered"

  # An omitted toolchain list falls back to the [defaults] list, so nothing is
  # silently unmanaged: no default is host-gated any more, so all of them render on.
  rendered="$(PROFILE=tight DOTFILES_MACHINE_ID="unregistered-machine" config_render "$src")" \
    || fail "the tight profile render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.host.restricted == true
    and .data.toolchains.agy == true
    and ([.data.toolchains | to_entries[] | select(.value == false) | .key] | length) == 0
  ' >/dev/null || fail "restricted = true or the toolchain fallback did not render: $rendered"
}

@test "an unregistered machine with no PROFILE renders the minimal profile with age off" {
  local rendered
  rendered="$(unset PROFILE; DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
    || fail "the minimal profile render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.profile.name == "minimal"
    and (.data.host.ai_accounts | length) == 0
    and .data.host.personal_apps == false
    and .data.secrets.age == false
    and .data.personal.name == "Change Me"
    and ([.data.toolchains[] | select(. == true)] | length) == 0
  ' >/dev/null || fail "a machine that cannot pick must render the minimal profile: $rendered"
  ! printf '%s\n' "$rendered" | grep -q '^encryption:' \
    || fail "a keyless profile must render no encryption block: $rendered"

  rendered="$(unset PROFILE; DOTFILES_MACHINE_ID= config_render)" \
    || fail "the render failed without a machine id"
  printf '%s\n' "$rendered" | yq -e '.data.profile.name == "minimal"' >/dev/null \
    || fail "no machine id must fall back to the minimal profile: $rendered"
}

# Re-running init on a machine whose config already names a profile must keep it:
# a silent downgrade to minimal deletes the age identity and the profile's files.
# bats test_tags=slow
@test "re-init keeps a configured profile and falls back to minimal" {
  local src config rendered dest
  src="$(config_src)"
  unset PROFILE
  dest="$(chezmoi_dest)"
  config="$BATS_TEST_TMPDIR/config-full"
  mkdir -p "$config/chezmoi"
  printf 'data:\n  profile:\n    name: "full"\n' >"$config/chezmoi/chezmoi.yaml"
  DOTFILES_MACHINE_ID="unregistered-machine" \
    chezmoi init --config "$config/chezmoi/chezmoi.yaml" --destination "$dest" --source "$src" \
    </dev/null || fail "re-init with a current profile failed"
  rendered="$(cat "$config/chezmoi/chezmoi.yaml")"
  printf '%s\n' "$rendered" | yq -e '
    .data.profile.name == "full"
    and (.data.host.ai_accounts | length) > 0
  ' >/dev/null || fail "re-init downgraded a machine whose config names full: $rendered"

  config="$BATS_TEST_TMPDIR/config-minimal"
  mkdir -p "$config/chezmoi"
  printf 'data:\n  personal:\n    name: "Fixture"\n' >"$config/chezmoi/chezmoi.yaml"
  DOTFILES_MACHINE_ID="unregistered-machine" \
    chezmoi init --config "$config/chezmoi/chezmoi.yaml" --destination "$dest" --source "$src" \
    </dev/null || fail "re-init without a current profile failed"
  rendered="$(cat "$config/chezmoi/chezmoi.yaml")"
  printf '%s\n' "$rendered" | yq -e '.data.profile.name == "minimal"' >/dev/null \
    || fail "a machine with no current profile did not fall back to minimal: $rendered"
}

@test "PROFILE=full enables every catalog account and toolchain" {
  local rendered want have
  want="$(python3 -c 'import sys, tomllib; print(",".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["account_order"]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  [ -n "$want" ] || fail "models.toml declares no ai.account_order"
  rendered="$(PROFILE=full DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
    || fail "the full profile render failed"
  have="$(printf '%s\n' "$rendered" | yq -r '.data.host.ai_accounts | join(",")')"
  [ "$have" = "$want" ] || fail "PROFILE=full gave '$have', want the catalog order '$want'"
  printf '%s\n' "$rendered" | yq -e '
    .data.profile.name == "full"
    and .data.host.personal_apps == true
    and .data.toolchains.agy == true
    and ([.data.toolchains | to_entries[] | select(.value == false) | .key] | length) == 0
  ' >/dev/null || fail "PROFILE=full left a toolchain off: $rendered"
}

@test "a profile with a key but no age recipient fails the render with its name" {
  local src
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/no-recipient"
  printf 'toolchains = ["core"]\n' >"$src/.profiles/no-recipient/profile.toml"
  printf 'not a real key\n' >"$src/.profiles/no-recipient/key.txt.age"
  run bash -c 'PROFILE=no-recipient DOTFILES_MACHINE_ID=unregistered-machine chezmoi --config "$2" --source "$1" execute-template --init -f "$1/.chezmoi.yaml.tmpl" </dev/null' _ "$src" "$(render_config)"
  [ "$status" -ne 0 ] || fail "a key with no age_recipient must fail the render: $output"
  [[ "$output" == *"no-recipient"*"age_recipient"* ]] || fail "the failure must name the profile: $output"
}

@test "PROFILE naming a keyless fixture profile renders its accounts and no age" {
  local src rendered
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/third-party"
  printf 'ai_accounts = ["github-copilot", "cursor"]\npersonal_apps = true\ntoolchains = ["ai"]\n' \
    >"$src/.profiles/third-party/profile.toml"
  rendered="$(PROFILE=third-party DOTFILES_MACHINE_ID="unregistered-machine" config_render "$src")" \
    || fail "the third-party profile render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.profile.name == "third-party"
    and (.data.host.ai_accounts | join(",")) == "github-copilot,cursor"
    and .data.host.personal_apps == true
    and .data.secrets.age == false
    and .data.gpg.sign == ""
  ' >/dev/null || fail "a keyless profile did not render its own accounts: $rendered"
  ! printf '%s\n' "$rendered" | grep -q '^encryption:' \
    || fail "a keyless profile must render no encryption block: $rendered"
}

@test "an unknown profile or AI account fails the render with its name" {
  run bash -c 'PROFILE=nope DOTFILES_MACHINE_ID=unregistered-machine chezmoi --config "$2" --source "$1" execute-template --init -f "$1/home/.chezmoi.yaml.tmpl" </dev/null' _ "$REPO_ROOT" "$(render_config)"
  [ "$status" -ne 0 ] || fail "an unknown profile must fail the render"
  [[ "$output" == *"Unknown profile: nope"* ]] || fail "the failure must name the profile: $output"

  local src
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/bad-account"
  printf 'ai_accounts = ["nope-not-an-account"]\n' >"$src/.profiles/bad-account/profile.toml"
  run bash -c 'PROFILE=bad-account DOTFILES_MACHINE_ID=unregistered-machine chezmoi --config "$2" --source "$1" execute-template --init -f "$1/.chezmoi.yaml.tmpl" </dev/null' _ "$src" "$(render_config)"
  [ "$status" -ne 0 ] || fail "an unknown AI account must fail the render"
  [[ "$output" == *"Unknown AI account: nope-not-an-account"* ]] || fail "the failure must name the account: $output"
}

@test "a profile key the config template does not read fails the render with its name" {
  local src
  src="$(config_src)"
  rm "$src/.profiles"
  mkdir -p "$src/.profiles/typo"
  printf 'toolchains = ["core"]\nrole_harness = { default = ["pi"] }\n' >"$src/.profiles/typo/profile.toml"
  run bash -c 'PROFILE=typo DOTFILES_MACHINE_ID=unregistered-machine chezmoi --config "$2" --source "$1" execute-template --init -f "$1/.chezmoi.yaml.tmpl" </dev/null' _ "$src" "$(render_config)"
  [ "$status" -ne 0 ] || fail "a misspelled profile key must fail the render: $output"
  [[ "$output" == *'profile.toml (typo): unknown key "role_harness"'* ]] \
    || fail "the failure must name the profile and the key: $output"
}

# bats test_tags=slow
@test "the config emits every host key a template reads, and no key nothing reads" {
  # The pair is the closure over data.host: a read the config never emits takes its
  # default silently, and a key emitted but never read is data nothing keeps honest.
  # One render answers both.
  local rendered emitted reads want
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)" || fail "the config render failed"
  emitted="$(printf '%s\n' "$rendered" | yq -r '.data.host | keys | .[]' | sort -u)"
  reads="$(grep -rhoIE 'dig "host" "[a-z_0-9]+"|get \.host "[a-z_0-9]+"|\.host\.[a-z_0-9]+' "$REPO_ROOT/home" \
    | sed -E 's/.*"([a-z_0-9]+)"$/\1/; s/.*\.host\.([a-z_0-9]+)$/\1/' | sort -u)"
  want="$(comm -23 <(printf '%s\n' "$reads") <(printf '%s\n' "$emitted") | tr '\n' ' ')"
  [ -z "$want" ] || fail "a template reads a host key the config never emits: $want"
  want="$(comm -13 <(printf '%s\n' "$reads") <(printf '%s\n' "$emitted") | tr '\n' ' ')"
  [ -z "$want" ] || fail "the config emits a host key no template reads: $want"
}

@test "registered host keys are 16 hex characters and no entry holds a hostname" {
  python3 - "$REPO_ROOT/home/.chezmoidata/hosts.toml" <<'PY'
import re, sys, tomllib

hosts = tomllib.load(open(sys.argv[1], "rb"))["hosts"]
# A hostname carries a dot-separated name or a bare serial; labels stay abstract.
hostname = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*(\.[A-Za-z0-9_-]+)+$")
serial = re.compile(r"^[A-Z0-9]{8,15}$")
for key, entry in hosts.items():
    if not re.fullmatch(r"[0-9a-f]{16}", key):
        sys.exit(f"host key {key!r} is not 16 lowercase hex characters")
    for field, value in entry.items():
        for item in value if isinstance(value, list) else [value]:
            if hostname.match(str(item)) or serial.match(str(item)):
                sys.exit(f"hosts.{key}.{field} looks like a hostname: {item!r}")
PY
}

# bats test_tags=slow
@test "an age-off machine manages no .age target" {
  local cfg="$BATS_TEST_TMPDIR/chezmoi.yaml" ignore="$BATS_TEST_TMPDIR/ignore" rendered
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '.data.secrets.age == false' >/dev/null || fail "the minimal profile must render with age off: $rendered"

  # The render helper runs on an empty config, so every key the ignore template
  # reads plain has to be in the fixture.
  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" \
    '{"host":{"distro":{"family":"darwin","id":"darwin"},"type":"desktop"},"secrets":{"age":false},"toolchains":{"ai":false,"kubernetes":false}}'
  grep -qxF '**/*.age' "$ignore" || fail "the age-off ignore file lacks the **/*.age catch-all"

  # The rendered hooks block really runs on managed, and its OS init step installs
  # tooling, so drop it with the cacheDir and list targets against a scratch home.
  printf '%s\n' "$rendered" | sed '/^cacheDir:/d;/^hooks:$/,/\.init\.sh"$/d' >"$cfg"
  run chezmoi --config "$cfg" --source "$REPO_ROOT" --destination "$BATS_TEST_TMPDIR/home" managed --exclude=externals --refresh-externals=never
  [ "$status" -eq 0 ] || fail "chezmoi managed failed against the rendered config: $output"
  ! printf '%s\n' "$output" | grep -q '\.age$' \
    || fail "an age-off machine manages an encrypted target: $(printf '%s\n' "$output" | grep '\.age$' | head -1)"
}

@test "a keyless profile's ignore file keeps the .age catch-all and no stripped target" {
  local ignore="$BATS_TEST_TMPDIR/keyless-ignore" name
  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" \
    '{"host":{"distro":{"family":"darwin","id":"darwin"},"type":"desktop"},"secrets":{"age":false},"toolchains":{"ai":false,"kubernetes":false}}'
  grep -qxF '**/*.age' "$ignore" || fail "the keyless ignore file lacks the **/*.age catch-all"

  # A keyless profile prunes the decrypted files the previous profile left behind,
  # so no entry here may shield one.
  for name in \
    .config/docker/buildkitd/buildkitd.work.toml \
    .config/git/work \
    .config/git/work-user \
    .config/maven/work.settings.xml \
    .config/ssh/config.d/personal.conf \
    .config/ssh/config.d/work.conf \
    .local/share/mkcert/rootCA-key.pem \
    .local/share/mkcert/rootCA.pem; do
    ! grep -qxF "$name" "$ignore" || fail "the keyless ignore file still lists $name"
  done
}

# bats test_tags=slow
@test "the private profiles share one age key and render its recipient" {
  local recipients rendered name
  recipients="$(python3 -c '
import sys, tomllib
for name in ("cedar", "birch"):
    print(tomllib.load(open(sys.argv[1] + "/" + name + "/profile.toml", "rb"))["age_recipient"])' \
    "$REPO_ROOT/home/.profiles" | sort -u)"
  [ "$(printf '%s\n' "$recipients" | grep -c .)" -eq 1 ] \
    || fail "the private profiles disagree on the age recipient: $recipients"
  python3 -c '
import pathlib, sys
sys.exit(pathlib.Path(sys.argv[1]).read_bytes() != pathlib.Path(sys.argv[2]).read_bytes())' \
    "$REPO_ROOT/home/.profiles/cedar/key.txt.age" "$REPO_ROOT/home/.profiles/birch/key.txt.age" \
    || fail "the private profiles no longer share one key"

  for name in cedar birch; do
    rendered="$(PROFILE="$name" DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
      || fail "the $name profile render failed"
    [ "$(printf '%s\n' "$rendered" | yq -r '.age.recipient')" = "$recipients" ] \
      || fail "profile $name did not render the shared recipient: $rendered"
    [ "$(printf '%s\n' "$rendered" | yq -r '.data.secrets.age')" = true ] \
      || fail "profile $name has a key but rendered age off: $rendered"
  done
}

# bats test_tags=slow
@test "the decrypt script follows the selected profile's key" {
  local home="$BATS_TEST_TMPDIR/age-home" other="$BATS_TEST_TMPDIR/other-profile" bin="$BATS_TEST_TMPDIR/bin"
  local script="$REPO_ROOT/home/.chezmoiscripts/before/run_onchange_before_00_decrypt-age-key.sh.tmpl"
  local identity="$home/.config/age/chezmoi.txt"
  local record="$identity.sha256" calls="$BATS_TEST_TMPDIR/decrypt-calls"
  local cedar hash
  mkdir -p "$home/.config/age" "$other" "$bin"
  printf 'a different key\n' >"$other/key.txt.age"

  # $1 profile dir, $2 age on/off — the rendered before_ script for that profile.
  render_script() {
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template \
      --override-data "$(jq -cn --arg d "$1" --arg h "$home" --argjson on "$2" \
        '{secrets:{age:$on},profile:{dir:$d,name:"fixture"},host:{home:$h}}')" \
      -f "$script"
  }
  # A stand-in for `chezmoi age decrypt -p --output OUT KEY`: it records the call
  # and writes OUT, so the rewrite path is observable without a passphrase.
  cat >"$bin/chezmoi" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" >>"$calls"
while [ \$# -gt 0 ]; do
    [ "\$1" = "--output" ] && { printf 'decrypted identity\\n' >"\$2"; exit 0; }
    shift
done
exit 1
EOF
  chmod +x "$bin/chezmoi"

  # One shared key: run_onchange sees the same script for both private profiles.
  # The cedar render is captured once and reused for both comparisons: same data,
  # same target state, so a second render could only show a different string.
  cedar="$(render_script "$REPO_ROOT/home/.profiles/cedar" true)"
  [ "$(printf '%s\n' "$cedar" | grep '^# Hash:')" \
    = "$(render_script "$REPO_ROOT/home/.profiles/birch" true | grep '^# Hash:')" ] \
    || fail "switching between the private profiles changes the rendered script"
  [ "$(render_script "$other" true | grep '^# Hash:')" \
    != "$(printf '%s\n' "$cedar" | grep '^# Hash:')" ] \
    || fail "a profile with its own key renders the same hash line"

  # An identity whose recorded hash matches the selected key is left alone: the
  # script exits before decrypting, so a switch between the private profiles never
  # asks for the passphrase again.
  printf 'existing identity\n' >"$identity"
  render_script "$REPO_ROOT/home/.profiles/birch" true >"$BATS_TEST_TMPDIR/birch.sh"
  hash="$(sed -n 's/^# Hash: //p' "$BATS_TEST_TMPDIR/birch.sh")"
  printf '%s\n' "$hash" >"$record"
  PATH="$bin:$PATH" bash "$BATS_TEST_TMPDIR/birch.sh" \
    || fail "the decrypt script failed on an identity that already matches"
  [ ! -e "$calls" ] || fail "a matching key hash still decrypted the key: $(cat "$calls")"
  [ "$(cat "$identity")" = "existing identity" ] || fail "a matching key hash rewrote the identity"

  # Deleting the identity is the documented way to force a re-decrypt, and a
  # truncated one leaves the next apply nothing to decrypt with: the record alone
  # must not exit before the identity is usable.
  rm -f "$identity"
  PATH="$bin:$PATH" bash "$BATS_TEST_TMPDIR/birch.sh" \
    || fail "the decrypt script failed on a missing identity"
  grep -q 'age decrypt' "$calls" || fail "a missing identity never decrypted the key"
  [ "$(cat "$identity")" = "decrypted identity" ] || fail "a missing identity was not restored"

  rm -f "$calls"
  : >"$identity"
  # A truncated identity changes the rendered script, so run_onchange re-runs it:
  # the hash line alone would not move.
  render_script "$REPO_ROOT/home/.profiles/birch" true >"$BATS_TEST_TMPDIR/empty.sh"
  grep -Fqx '# TargetMissing: true' "$BATS_TEST_TMPDIR/empty.sh" \
    || fail "an empty identity rendered no TargetMissing marker"
  PATH="$bin:$PATH" bash "$BATS_TEST_TMPDIR/birch.sh" \
    || fail "the decrypt script failed on an empty identity"
  grep -q 'age decrypt' "$calls" || fail "a matching record exited on an empty identity"
  [ "$(cat "$identity")" = "decrypted identity" ] || fail "an empty identity was not restored"
  render_script "$REPO_ROOT/home/.profiles/birch" true >"$BATS_TEST_TMPDIR/filled.sh"
  ! grep -q '^# TargetMissing:' "$BATS_TEST_TMPDIR/filled.sh" \
    || fail "a usable identity rendered a TargetMissing marker"

  # A profile with a different key rewrites the identity through a temporary file
  # and records the new hash, so the next run is a no-op again.
  render_script "$other" true >"$BATS_TEST_TMPDIR/other.sh"
  PATH="$bin:$PATH" bash "$BATS_TEST_TMPDIR/other.sh" \
    || fail "the decrypt script failed to replace a stale identity"
  grep -q 'age decrypt' "$calls" || fail "a changed key hash never decrypted the key"
  [ "$(cat "$identity")" = "decrypted identity" ] || fail "a changed key hash did not replace the identity"
  # other.sh was rendered from the same data and the same usable identity as
  # this hash check, so its Hash line is the hash the script had to record.
  [ "$(cat "$record")" = "$(sed -n 's/^# Hash: //p' "$BATS_TEST_TMPDIR/other.sh")" ] \
    || fail "the script did not record the key hash it wrote"
  [ ! -e "$identity.new" ] || fail "the decrypt left its temporary file behind"

  # A keyless profile removes the identity and its record, and never decrypts.
  # A failed or interrupted decrypt leaves its temporary file behind, so the
  # keyless branch clears that too.
  printf 'partial identity\n' >"$identity.new"
  render_script "$REPO_ROOT/home/.profiles/minimal" false >"$BATS_TEST_TMPDIR/keyless.sh"
  bash "$BATS_TEST_TMPDIR/keyless.sh" || fail "the keyless decrypt script failed"
  [ ! -e "$identity" ] || fail "a keyless profile kept the identity"
  [ ! -e "$record" ] || fail "a keyless profile kept the identity's hash record"
  [ ! -e "$identity.new" ] || fail "a keyless profile kept the decrypt's temporary file"
  ! grep -q 'chezmoi age decrypt' "$BATS_TEST_TMPDIR/keyless.sh" \
    || fail "a keyless profile still decrypts a key"
}

@test "an age-on config with no profile key renders the decrypt script empty" {
  local cfg="$BATS_TEST_TMPDIR/old-chezmoi.yaml" script rendered
  script="$REPO_ROOT/home/.chezmoiscripts/before/run_onchange_before_00_decrypt-age-key.sh.tmpl"
  # A machine that applied this repo before profiles existed: age is on and the
  # config names no profile until it runs chezmoi init again.
  write_fixture_config "$cfg" amd64 '"ubuntu"' linux ubuntu
  rendered="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"secrets":{"age":true}}' \
    execute-template -f "$script")" \
    || fail "an age-on config without a profile key fails to render the decrypt script"
  [ -z "$rendered" ] || fail "a config without a profile key rendered a decrypt script: $rendered"
}

# bats test_tags=slow
@test "the distro table resolves this machine's layers and its engine, and every engine site reads that value" {
  local out="$BATS_TEST_TMPDIR/distro" rendered arch
  mkdir -p "$out"
  rendered="$(PROFILE=full DOTFILES_MACHINE_ID="unregistered-machine" config_render)" || fail "the config render failed"
  printf '%s\n' "$rendered" | yq -o=json '.data' >"$out/data.json"
  arch="$(chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template '{{ .chezmoi.arch }}')"

  # Detection, not a host entry: the rendered distro is one single table entry,
  # and only an Intel Mac layers the macports entry.
  python3 - "$REPO_ROOT/home/.chezmoidata/distros.toml" "$out/data.json" "$arch" <<'PY' || fail "the rendered distro does not follow distros.toml"
import json, sys, tomllib

names = tomllib.load(open(sys.argv[1], "rb"))["distros"]
host = json.load(open(sys.argv[2]))["host"]
arch = sys.argv[3]
got = host["distro"]
matched = [k for k, v in names.items()
            if k != "order" and v["scripts"] == got["id"] and v["layers"] == got["layers"]]
if len(matched) != 1:
    sys.exit(f"rendered distro {got} matches no single distros.toml entry")
name = matched[0]
if got["family"] != names[name]["family"]:
    sys.exit(f"rendered family {got['family']} is not {name}'s {names[name]['family']}")
if names[name]["family"] == "darwin":
    want = "macports" if arch == "amd64" else "darwin"
    if name != want:
        sys.exit(f"an {arch} macOS host resolved {name}, want {want}")
PY

  # One computed value: omlx on Apple Silicon and llama.cpp everywhere else, and
  # the preset, the shell exports and the omlx wiring all follow it.
  local engine
  engine="$(yq -r '.host.llm_engine' "$out/data.json")"
  [ "$engine" = "$(python3 -c 'import json,sys; h=json.load(open(sys.argv[1]))["host"]; print("omlx" if h["distro"]["family"] == "darwin" and h["arch"] == "arm64" else "llamacpp")' "$out/data.json")" ] \
    || fail "the rendered llm_engine is not the host's own engine: $engine"
  local data
  data="$(cat "$out/data.json")"
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$out/config.json" "$data"
  jq -e --arg e "$engine" '.engine == $e' "$out/config.json" >/dev/null || fail "the local catalog disagrees with llm_engine $engine"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/exports.sh" "$data"
  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$out/models.ini" "$data"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_83_configure-omlx.sh.tmpl" "$out/omlx.sh" "$data"
  sh -n "$out/exports.sh"
  if [ "$engine" = omlx ]; then
    grep -Fq 'export OMLX_MODEL_DIR=' "$out/exports.sh" || fail "an omlx host lacks its model dir export"
    [ ! -s "$out/models.ini" ] || fail "an omlx host rendered the llama.cpp preset"
    grep -Fq 'sync_model_link' "$out/omlx.sh" || fail "an omlx host renders no omlx wiring"
  else
    grep -Fq 'export LLAMA_CPP_MODELS_PRESET=' "$out/exports.sh" || fail "a llama.cpp host lacks its preset export"
    grep -Fq 'version = 1' "$out/models.ini" || fail "a llama.cpp host renders no preset"
    ! grep -q 'sync_model_link' "$out/omlx.sh" || fail "a llama.cpp host renders the omlx wiring"
  fi
}

@test "a distro outside the table fails init with the unsupported-distribution message" {
  local src
  src="$(config_src)"
  printf '[defaults]\ntoolchains = []\n\n[hosts]\n' >"$src/.chezmoidata/hosts.toml"
  printf '[distros]\norder = []\n' >"$src/.chezmoidata/distros.toml"
  run env DOTFILES_MACHINE_ID="unregistered-machine" bash -c \
    'chezmoi --config "$2" --source "$1" execute-template --init -f "$1/.chezmoi.yaml.tmpl" </dev/null' _ "$src" "$(render_config)"
  [ "$status" -ne 0 ] || fail "a machine outside the distro table must fail init: $output"
  [[ "$output" == *"Unsupported distribution: "* ]] || fail "the failure must carry the unsupported-distribution message: $output"
}

# bats test_tags=slow
@test "every toolchain gates its config roots and each profile still renders its host data" {
  local ignore="$BATS_TEST_TMPDIR/ignore-toolchains" path profile rendered agy_apps apps_on spec
  local host='"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin"]},"interactive":true,"restricted":false,"type":"desktop"},"secrets":{"age":true}'
  toolchains() {
    printf '"toolchains":{"agy":%s,"ai":true,"bb":%s,"claude":true,"cloud":false,"codex":%s,"docker":true,"extra":false,"golang":false,"iac":false,"java":false,"kubernetes":false,"node":true,"paseo":%s,"pi":true,"python":true,"rust":false}' "$1" "$2" "$3" "$4"
  }

  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" "{$host,$(toolchains true true true true)}"
  ! grep -qE '^(\.config/gemini|\.gemini|\.config/codex)' "$ignore" || fail "an enabled host ignores its own config root"
  ! grep -qE '^(\.local/share/paseo|\.paseo)' "$ignore" || fail "an app host ignores its own daemon directory"
  ! grep -qE '^(\.local/share/bb|\.bb)' "$ignore" || fail "an app host ignores its own data directory"

  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" "{$host,$(toolchains false false false false)}"
  # The XDG tree and the compatibility symlink at the legacy name go together:
  # ignoring one and not the other leaves a target behind on a host without agy.
  for path in .config/gemini .config/gemini/** .gemini; do
    grep -Fqx "$path" "$ignore" || fail "a host without the agy toolchain still manages $path"
  done
  # codex has no legacy name: CODEX_HOME points at the XDG tree, so only the tree
  # itself is ever gated.
  for path in .config/codex .config/codex/**; do
    grep -Fqx "$path" "$ignore" || fail "a host without the codex toolchain still manages $path"
  done
  ! grep -qE '^\.codex' "$ignore" || fail "the ignore list manages a ~/.codex codex never gets"
  for path in .local/share/paseo .local/share/paseo/** .paseo .local/share/bb .local/share/bb/** .bb .local/bin/agent-claude; do
    grep -Fqx "$path" "$ignore" \
      || fail "a host without the app toolchains still manages $path: $(grep -E '^(\.local/share/(paseo|bb)|\.paseo|\.bb|\.local/bin)' "$ignore")"
  done

  # agy and codex ride on the personal Mac and the everything host, not the work
  # Mac (Antigravity is employer-managed) or minimal; both apps ride every profile
  # but the keyless ones: an ephemeral or CI host is not a control-app host.
  for spec in cedar:true:true full:true:true birch:false:true minimal:false:false; do
    profile="${spec%%:*}"
    spec="${spec#*:}"
    agy_apps="${spec%%:*}"
    apps_on="${spec##*:}"
    rendered="$(PROFILE="$profile" DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
      || fail "the $profile config render failed"
    for tc in agy codex; do
      [ "$(printf '%s\n' "$rendered" | yq -r ".data.toolchains.$tc")" = "$agy_apps" ] \
        || fail "the $profile profile renders $tc wrong: $(printf '%s\n' "$rendered" | yq -r ".data.toolchains.$tc")"
    done
    for app in paseo bb; do
      [ "$(printf '%s\n' "$rendered" | yq -r ".data.toolchains.$app")" = "$apps_on" ] \
        || fail "the $profile profile renders $app wrong"
    done
  done
}

# bats test_tags=slow
@test "editor settings merge from one managed JSON and the extensions script lists that same list" {
  local src="$REPO_ROOT/home/private_dot_config/Code/User/modify_settings.json"
  local out="$BATS_TEST_TMPDIR/editors"
  mkdir -p "$out"

  render_modify_with_stdin "$src" '' "$out/empty.json"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/editors/settings.json" "$out/managed.json"
  [ "$(jq -S 'keys' "$out/managed.json")" = "$(jq -S 'keys' "$out/empty.json")" ] \
    || fail "empty stdin did not yield exactly the managed keys"

  render_modify_with_stdin "$src" '{"my.userKey": 1, "editor.fontSize": 99}' "$out/merge.json"
  jq -e '."my.userKey" == 1 and ."editor.fontSize" == 14' "$out/merge.json" >/dev/null \
    || fail "a user key was lost or a managed key was not enforced"

  # settings.json is JSONC, so comments and trailing commas must parse, and the
  # patched output must stay JSONC instead of being round-tripped through JSON.
  render_modify_with_stdin "$src" '{
  // keep me
  "my.userKey": 1, /* inline */
}' "$out/jsonc.json"
  grep -qF '// keep me' "$out/jsonc.json" || fail "JSONC stdin with comments lost its comment"
  grep -qF '"my.userKey": 1' "$out/jsonc.json" || fail "JSONC stdin with comments lost the user key"
  grep -qF '"editor.tabSize":2' "$out/jsonc.json" || fail "JSONC stdin with comments did not gain the managed key"

  # Truncated JSONC must fail loudly rather than silently resetting user settings.
  run bash -c 'printf "%s" "{\"my.userKey\": 1" | chezmoi --config "$3" --source "$1" execute-template --with-stdin -f "$2"' _ "$REPO_ROOT" "$src" "$(render_config)"
  [ "$status" -ne 0 ] || fail "malformed JSONC stdin was accepted silently"
  [[ "$output" == *parseJsonc* ]] || fail "malformed JSONC stdin failed outside parseJsonc: $output"

  # The rendered script is the only list: each id it names is installed by both
  # binaries, and its hash line is what makes an apply reinstall.
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/common/run_onchange_after_36_install-editor-extensions.sh.tmpl" "$out/extensions.sh"
  grep -qE '^# extensions hash: [0-9a-f]{64}$' "$out/extensions.sh" || fail "the extensions script lost its run_onchange hash line"
  local ext ids
  ids="$(sed -n 's/^    "\([^"]*\)" \\$/\1/p' "$out/extensions.sh" | sort -u)"
  [ "$(printf '%s\n' "$ids" | grep -c .)" -ge 5 ] || fail "the extensions script names too few ids: $ids"
  for ext in $ids; do
    [ "$(grep -cF "\"$ext\"" "$out/extensions.sh")" -eq 2 ] || fail "the extensions script does not install $ext for both code and cursor"
  done
}

# One chezmoi render and one JSON validation per modify_ template: a per-file
# subprocess loop that exceeds the fast budget share, so it runs in the full
# suite only.
# bats test_tags=slow
@test "every modify_ template that merges into a stored document patches it in place" {
  local out="$BATS_TEST_TMPDIR/in-place" i src f input override a_off m_off
  local data='{"host":{"ai_accounts":["home-ai","deepseek","google","openai"]}}'
  mkdir -p "$out"
  # One entry per template, each carrying the tail of a document a host would really
  # have: a key the managed merge must keep, and an operator comment, which is what a
  # round trip through toPrettyJson destroys. The first two are the Code editor
  # settings templates, whose managed keys include editor.fontSize.
  local -a srcs=(
    "$REPO_ROOT/home/private_dot_config/Code/User/modify_settings.json"
    "$REPO_ROOT/home/private_Library/private_Application Support/private_Code/private_User/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/Cursor/User/modify_settings.json"
    "$REPO_ROOT/home/private_Library/private_Application Support/private_Cursor/private_User/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/private_claude/modify_private_dot_claude.json"
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json"
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/exact_subagent/modify_config.json"
    "$REPO_ROOT/home/private_dot_config/gemini/config/modify_hooks.json"
    "$REPO_ROOT/home/private_dot_local/share/bb/modify_config.json"
    "$REPO_ROOT/home/private_dot_local/share/paseo/modify_config.json"
  )
  local -a tails=(
    '"a": 1'
    '"a": 1'
    '"my.userKey": 1'
    '"my.userKey": 1'
    '"userCustomFlag": true'
    '"oauthAccount": {"emailAddress": "a@b"}, "projects": {"/w/~/repo": {"allowedTools": ["Bash(rm:*)"]}}'
    '"userNote": "keep-me"'
    '"custom-oauth": {"type": "oauth"}'
    '"userKey": "keep-me"'
    '"foreignAction": {"run": "x"}'
    '"customModels": [{"providerId": "claude-code"}]'
    '"uiSidebar": {"width": 320}'
  )
  [ "${#srcs[@]}" -eq "${#tails[@]}" ] || fail "the template and document lists are out of step"

  for i in "${!srcs[@]}"; do
    src="${srcs[$i]}"
    if [ "$i" -lt 2 ]; then override=''; else override="$data"; fi
    f="$out/$i.jsonc"
    printf -v input '{\n  // keep me\n%s\n}' "${tails[$i]}"
    render_modify_with_stdin "$src" "$input" "$f" "$override" \
      || fail "$(basename "$src") failed on JSONC stdin: $(cat "$f")"
    grep -qF '// keep me' "$f" || fail "the comment was lost from $(basename "$src"): $(cat "$f")"
    # The comment is on its own line, so dropping those lines leaves the document.
    grep -v '^[[:space:]]*//' "$f" | python3 -c 'import json,sys; json.load(sys.stdin)' \
      || fail "$(basename "$src") rendered invalid JSON: $(cat "$f")"
    if [ "$i" -lt 2 ]; then
      grep -qF '"a": 1' "$f" || fail "the user's key was lost from $(basename "$src")"
      grep -qF '"editor.fontSize":14' "$f" || fail "the managed key was not inserted by $(basename "$src")"
      a_off="$(grep -boF '"a": 1' "$f" | cut -d: -f1)"
      m_off="$(grep -boF '"editor.fontSize":' "$f" | cut -d: -f1)"
      [ "$a_off" -lt "$m_off" ] || fail "the managed key was inserted before the user's key by $(basename "$src")"
    fi

    f="$out/$i-empty.json"
    render_modify_with_stdin "$src" '' "$f" "$override" || fail "$(basename "$src") failed on empty stdin"
    jq -e 'type == "object" and length > 0' "$f" >/dev/null \
      || fail "empty stdin gained no managed keys from $(basename "$src"): $(cat "$f")"
    if [ "$i" -lt 2 ]; then
      # Empty stdin has no comments, so it must be plain JSON with the editor defaults.
      python3 -c 'import json,sys; json.load(sys.stdin)' <"$f" || fail "empty stdin did not render valid JSON in $(basename "$src")"
      jq -e '."editor.fontSize" == 14' "$f" >/dev/null || fail "empty stdin gained no managed keys from $(basename "$src")"
    fi
    # Only a fresh document is formatted, so a fresh one is never one minified line.
    [ "$(wc -l <"$f")" -gt 1 ] || fail "empty stdin rendered one minified line in $(basename "$src"): $(cat "$f")"
    [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = '\n' ] || fail "empty stdin render lost its trailing newline in $(basename "$src")"
  done

  # A JSONC remove of an absent path errors, so every removal is guarded. A document
  # holding none of the denied keys must render exactly the empty-stdin managed result.
  mkdir -p "$out/guards"
  local -a guarded=(
    "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json"
  )
  for i in "${!guarded[@]}"; do
    src="${guarded[$i]}"
    f="$out/guards/$i-absent.json"
    render_modify_with_stdin "$src" '{"userKey": 1}' "$f" "$data" \
      || fail "$(basename "$src") failed on a document without any denied key: $(cat "$f")"
    render_modify_with_stdin "$src" '' "$out/guards/$i-empty.json" "$data" || fail "$(basename "$src") failed on empty stdin"
    [ "$(jq -S 'del(.userKey)' "$f")" = "$(jq -S . "$out/guards/$i-empty.json")" ] \
      || fail "$(basename "$src") did not produce the managed result from a document without any denied key"
  done
}

# bats test_tags=slow
@test "every OS/arch/host-type cell archives cleanly and lists its managed paths" {
  local cfg="$BATS_TEST_TMPDIR/fixture-chezmoi.yaml"
  cat >"$cfg" <<EOF
# Purpose-built render config: every toolchain on, so every layer archives.
destDir: "$BATS_TEST_TMPDIR/home"
sourceDir: "$REPO_ROOT/home"
data:
  brew:
    path: "/nonexistent/brew"
  gpg:
    encrypt: ""
    sign: ""
  host:
    arch: "amd64"
    distro:
      family: "linux"
      id: "ubuntu"
    home: "$BATS_TEST_TMPDIR/home"
    interactive: false
    personal_apps: true
    restricted: false
    source: "$REPO_ROOT/home"
    type: "desktop"
  personal:
    email: "matrix@example.com"
    name: "Matrix Test"
    username: "matrix"
  secrets:
    age: false
  toolchains:
    ai: true
    claude: true
    cloud: true
    docker: true
    extra: true
    golang: true
    iac: true
    java: true
    kubernetes: true
    node: true
    pi: true
    python: true
    rust: true
EOF
  mkdir -p "$BATS_TEST_TMPDIR/home"

  # The personal-apps switch archives both ways on the Ubuntu desktop cell, and
  # every other cell archives with it on.
  local -a cells=() pids=() labels=()
  local spec family id arch htype variant
  for spec in \
    "linux:ubuntu:amd64:desktop:both" \
    "darwin:darwin:amd64:desktop" \
    "darwin:darwin:arm64:desktop" \
    "linux:ubuntu:arm64:desktop" \
    "linux:ubuntu:amd64:wsl" \
    "linux:fedora:amd64:desktop" \
    "linux:archlinux:amd64:ephemeral"
  do
    # One cell runs both switch sets and every other cell the personal one, so both
    # sets archive without paying for fourteen archives.
    if [ "${spec##*:}" = both ]; then
      cells+=("${spec%:*}:personal" "${spec%:*}:employer")
    else
      cells+=("$spec:personal")
    fi
  done

  # Run matrix cells in parallel batches (portable across bash 3.2+; close Bats FD 3)
  local ncpu
  ncpu="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  local idx=0 batch_size=$(( ncpu > 8 ? 8 : (ncpu < 4 ? 4 : ncpu) )) cell err_f i
  while [ "$idx" -lt "${#cells[@]}" ]; do
    pids=()
    labels=()
    for ((i = 0; i < batch_size && idx < ${#cells[@]}; i++, idx++)); do
      cell="${cells[$idx]}"
      IFS=':' read -r family id arch htype variant <<<"$cell"
      err_f="$BATS_TEST_TMPDIR/err-${id}-${arch}-${htype}-${variant}.txt"
      labels+=("${id}/${arch}/${htype}/${variant}:${err_f}")
      (
        set -o pipefail
        # The archive renders every script template, and the migration script
        # lstat's $HOME for legacy state; a sandbox may deny the operator's real
        # home, so the cell walks the scratch one the fixture already uses.
        export HOME="$BATS_TEST_TMPDIR/home"
        override="$(jq -cn --arg family "$family" --arg id "$id" --arg arch "$arch" \
          --arg htype "$htype" --arg variant "$variant" \
          '{host:{arch:$arch,distro:{family:$family,id:$id,layers:[$id]},type:$htype,
            personal_apps:($variant == "personal")}}')"
        if ! out="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" \
          archive --exclude=externals --refresh-externals=never --output /dev/null 2>&1)"; then
          printf 'archive failed for %s/%s/%s/%s: %s\n' "$id" "$arch" "$htype" "$variant" "$out" >"$err_f"
          exit 1
        fi
        chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" managed --refresh-externals=never \
          >"$BATS_TEST_TMPDIR/managed-${id}-${arch}-${htype}-${variant}.txt"
      ) 3>&- &
      pids+=("$!")
    done
    for i in "${!pids[@]}"; do
      if ! wait "${pids[$i]}"; then
        err_f="${labels[$i]#*:}"
        fail "$(cat "$err_f" 2>/dev/null || printf 'cell failed: %s' "${labels[$i]%%:*}")"
      fi
    done
  done

  # WSL excludes docker-ce while the Ubuntu desktop keeps it.
  local wsl_pkgs ubuntu_pkgs
  wsl_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]},"type":"wsl"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ubuntu_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]},"type":"desktop"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ! printf '%s' "$wsl_pkgs" | grep -qw 'docker-ce' || fail "WSL system packages unexpectedly include docker-ce: $wsl_pkgs"
  printf '%s' "$ubuntu_pkgs" | grep -qw 'docker-ce' || fail "Ubuntu desktop system packages are missing docker-ce: $ubuntu_pkgs"
}

# bats test_tags=slow
@test "profiles render their own file variants and keyless ones render none" {
  local out="$BATS_TEST_TMPDIR/variants"
  local buildkitd="$REPO_ROOT/home/private_dot_config/exact_docker/exact_buildkitd/buildkitd.toml.tmpl"
  local ssh="$REPO_ROOT/home/private_dot_config/exact_private_ssh/exact_config.d/profile.conf.tmpl"
  local env="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/profile.sh.tmpl"
  local maven="$REPO_ROOT/home/private_dot_config/exact_maven/settings.xml.tmpl"
  mkdir -p "$out"
  profile_fixture

  render_profile_target "$ssh" "$out/ssh-work.conf" "$FIXTURE_PROFILES/work" \
    || fail "the work profile's ssh config failed to render"
  grep -Fqx 'Host work.example' "$out/ssh-work.conf" \
    || fail "the profile's ssh config did not render: $(cat "$out/ssh-work.conf")"
  render_profile_target "$buildkitd" "$out/buildkitd-work.toml" "$FIXTURE_PROFILES/work" \
    || fail "the work profile's buildkitd config failed to render"
  grep -Fq 'mirrors = ["work.example"]' "$out/buildkitd-work.toml" \
    || fail "the profile's buildkitd config did not render: $(cat "$out/buildkitd-work.toml")"
  render_profile_target "$maven" "$out/maven-work.xml" "$FIXTURE_PROFILES/work" \
    || fail "the work profile's maven settings failed to render"
  python3 - "$out/maven-work.xml" <<'PY' || fail "the profile's maven fragment did not render: $(cat "$out/maven-work.xml")"
import sys, xml.etree.ElementTree as ET
have = [child.tag.split("}")[-1] for child in ET.parse(sys.argv[1]).getroot()]
assert have == ["localRepository", "proxies"], have
PY
  render_profile_target "$env" "$out/env-work.sh" "$FIXTURE_PROFILES/work" '{"env":{"GOPROXY":"direct"}}' \
    || fail "the work profile's env export failed to render"
  grep -Fqx 'export GOPROXY="direct"' "$out/env-work.sh" \
    || fail "the profile's [env] table did not render: $(cat "$out/env-work.sh")"

  # The other profile owns only its ssh config: the work-only targets go, and
  # the shared buildkitd default comes back.
  render_profile_target "$ssh" "$out/ssh-personal.conf" "$FIXTURE_PROFILES/personal" \
    || fail "the personal profile's ssh config failed to render"
  grep -Fqx 'Host personal.example' "$out/ssh-personal.conf" \
    || fail "the personal profile's ssh config did not render: $(cat "$out/ssh-personal.conf")"
  render_profile_target "$buildkitd" "$out/buildkitd-personal.toml" "$FIXTURE_PROFILES/personal" \
    || fail "the personal profile's buildkitd config failed to render"
  ! grep -q 'work.example' "$out/buildkitd-personal.toml" \
    || fail "the personal profile kept the work buildkitd config: $(cat "$out/buildkitd-personal.toml")"
  grep -Fqx 'insecure = false' "$out/buildkitd-personal.toml" \
    || fail "the personal profile lost the default buildkitd config: $(cat "$out/buildkitd-personal.toml")"
  # The default branch ends with one newline; the work profile's variant keeps
  # exactly the bytes of its own file.
  python3 - "$out/buildkitd-personal.toml" "$out/buildkitd-work.toml" <<'PY' \
    || fail "the buildkitd default or variant line ending is wrong"
import sys
default, variant = (open(path, "rb").read() for path in sys.argv[1:3])
assert default == b'[registry."docker.io"]\ninsecure = false\n', default
assert variant == b'[registry."docker.io"]\n  mirrors = ["work.example"]\n', variant
PY
  render_profile_target "$maven" "$out/maven-personal.xml" "$FIXTURE_PROFILES/personal" \
    || fail "the personal profile's maven settings failed to render"
  python3 - "$out/maven-personal.xml" <<'PY' || fail "the personal profile rendered a maven fragment: $(cat "$out/maven-personal.xml")"
import sys, xml.etree.ElementTree as ET
have = [child.tag.split("}")[-1] for child in ET.parse(sys.argv[1]).getroot()]
assert have == ["localRepository"], have
PY
  render_profile_target "$env" "$out/env-personal.sh" "$FIXTURE_PROFILES/personal" \
    || fail "the personal profile's env export failed to render"
  [ ! -s "$out/env-personal.sh" ] \
    || fail "a profile without [env] rendered exports: $(cat "$out/env-personal.sh")"

  # Age off reaches no decrypt, even though the profile ships an .age variant.
  chezmoi --config "$FIXTURE_CONFIG" --source "$REPO_ROOT" \
    --override-data "$(jq -cn --arg d "$FIXTURE_PROFILES/work" '{profile: {dir: $d, name: "fixture"}, secrets: {age: false}}')" \
    execute-template -f "$ssh" >"$out/ssh-work-noage.conf" \
    || fail "the work profile's ssh config failed to render with age off"
  [ ! -s "$out/ssh-work-noage.conf" ] \
    || fail "an age-off host decrypted the profile's ssh config: $(cat "$out/ssh-work-noage.conf")"

  local out="$BATS_TEST_TMPDIR/keyless" cfg="$BATS_TEST_TMPDIR/keyless-chezmoi.yaml" tmpl name
  local buildkitd="$REPO_ROOT/home/private_dot_config/exact_docker/exact_buildkitd/buildkitd.toml.tmpl"
  local ssh="$REPO_ROOT/home/private_dot_config/exact_private_ssh/exact_config.d/profile.conf.tmpl"
  local env="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/profile.sh.tmpl"
  local maven="$REPO_ROOT/home/private_dot_config/exact_maven/settings.xml.tmpl"
  mkdir -p "$out"
  # A config rendered before profiles existed carries no .profile at all, so the
  # helper must fall through instead of failing the render.
  write_fixture_config "$cfg" arm64 '"darwin"'

  # The shipped minimal profile owns no variants, and rendering it never reaches
  # decrypt: the files are simply absent.
  local -a dirs=("$REPO_ROOT/home/.profiles/minimal" "")
  local i
  for i in 0 1; do
    mkdir -p "$out/$i"
    for tmpl in "$ssh" "$buildkitd" "$env" "$maven"; do
      name="$(basename "$tmpl")"
      if [ -n "${dirs[$i]}" ]; then
        render_profile_target "$tmpl" "$out/$i/$name" "${dirs[$i]}" \
          || fail "$name failed to render for a keyless profile"
      else
        chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template -f "$tmpl" >"$out/$i/$name" \
          || fail "$name failed to render without a profile"
      fi
    done
    [ ! -s "$out/$i/profile.conf.tmpl" ] || fail "a keyless profile rendered an ssh config: $(cat "$out/$i/profile.conf.tmpl")"
    [ ! -s "$out/$i/profile.sh.tmpl" ] || fail "a keyless profile rendered env exports: $(cat "$out/$i/profile.sh.tmpl")"
    grep -Fqx 'insecure = false' "$out/$i/buildkitd.toml.tmpl" \
      || fail "a keyless profile lost the default buildkitd config: $(cat "$out/$i/buildkitd.toml.tmpl")"
    python3 - "$out/$i/settings.xml.tmpl" <<'PY' || fail "a keyless profile rendered a maven fragment: $(cat "$out/$i/settings.xml.tmpl")"
import sys, xml.etree.ElementTree as ET
have = [child.tag.split("}")[-1] for child in ET.parse(sys.argv[1]).getroot()]
assert have == ["localRepository"], have
PY
  done
}

# bats test_tags=slow
@test "zsh plugin externals render tracking default branches with exact=true and a weekly refreshPeriod" {
  local out="$BATS_TEST_TMPDIR/zsh-externals.toml"
  render_with_data "$REPO_ROOT/home/.chezmoiexternals/zsh.toml.tmpl" "$out"

  python3 - "$out" <<'PY'
import re, sys, tomllib

data = tomllib.loads(open(sys.argv[1], "rb").read().decode("utf-8"))
expected = {
    ".config/zsh/plugins/zsh-autosuggestions",
    ".config/zsh/plugins/zsh-syntax-highlighting",
    ".config/zsh/plugins/fzf-tab",
}
assert set(data.keys()) == expected, f"unexpected targets: {set(data.keys())}"
# Track-latest policy: branch refs, never SHA pins.
branch_re = re.compile(r"^https://github\.com/[^/]+/[^/]+/archive/(master|main)\.tar\.gz$")
for target, entry in data.items():
    assert entry.get("type") == "archive", f"{target}: type != archive"
    assert entry.get("exact") is True, f"{target}: exact != true"
    assert entry.get("refreshPeriod") == "168h", f"{target}: refreshPeriod != 168h: {entry.get('refreshPeriod')}"
    assert branch_re.match(entry.get("url", "")), f"{target}: url does not track a default branch: {entry.get('url')}"
PY
}

@test "mise's paranoid trust covers the checkout and the agent worktrees roots, nothing wider" {
  local out="$BATS_TEST_TMPDIR/mise-trust"
  mkdir -p "$out"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_mise/mise.toml.tmpl" "$out/mise.toml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"home":"/home/testuser","interactive":true,"restricted":false,"source":"/home/testuser/dotfiles/home","type":"desktop"},"toolchains":{"ai":false,"kubernetes":false}}'
  python3 -c '
import sys, tomllib
s = tomllib.load(open(sys.argv[1], "rb"))["settings"]
assert s["paranoid"] is True, s
# An exact list: a broader entry (home, TMPDIR) or a missing one both fail.
assert s["trusted_config_paths"] == [
    "/home/testuser/dotfiles",
    "/home/testuser/.local/share/bb/plugins/environment-git-worktree/host-data/worktrees",
    "/home/testuser/.local/share/chezmoi.wt",
    "/home/testuser/.local/share/paseo/worktrees",
], s
' "$out/mise.toml"
}

@test "repo mise tasks are not shadowed by mise built-in commands or aliases" {
  # A built-in (or alias) always wins over a task of the same name in `mise <task>`.
  local builtins tasks clash
  builtins="$(mise usage | awk '
    /^cmd / { print $2; after = 1; next }
    after && /^    alias / { for (i = 2; i <= NF; i++) if ($i ~ /^[a-z]/) print $i }
    { after = 0 }' | sort -u)"
  [ "$(printf '%s\n' "$builtins" | grep -c .)" -gt 40 ] || fail "could not parse mise built-ins"
  tasks="$(cd "$REPO_ROOT" && mise tasks ls --json | jq -r '.[].name' | sort -u)"
  [ -n "$tasks" ] || fail "no repo mise tasks found"
  # grep needs no shared collation; comm requires both inputs sorted the same way.
  clash="$(grep -Fx -f <(printf '%s\n' "$builtins") <(printf '%s\n' "$tasks") || true)"
  [ -z "$clash" ] || fail "tasks shadowed by mise built-ins: $clash"
}

@test "wildcard ssh defaults are named last so specific host blocks win" {
  local dir="$REPO_ROOT/home/private_dot_config/exact_private_ssh/exact_config.d"
  assert [ -f "$dir/z-defaults.conf" ]
  [ ! -e "$dir/common.conf" ] || fail "common.conf is back, and it sorts before every Host block"

  # OpenSSH keeps the first value it obtains, so one file only may own `Host *`,
  # and it must be the one that sorts last. Encrypted entries cannot be read here,
  # so this covers every readable file; the .age ones fall to the sort check below.
  local f declared=()
  for f in "$dir"/*.conf "$dir"/*.conf.age; do
    [ -f "$f" ] || continue
    if grep -aqE '^Host[[:space:]]+\*([[:space:]]|$)' "$f"; then
      declared+=("$(basename "$f")")
    fi
  done
  [ "${#declared[@]}" -eq 1 ] || fail "Host * stanza declared by more than one file: ${declared[*]}"
  [ "${declared[0]}" = z-defaults.conf ] || fail "Host * stanza belongs to ${declared[0]}, which does not load last"

  # config.d/*.conf is included in glob order, and glob order follows the locale,
  # so both the byte and the en_US collation must put the defaults last.
  local locale last
  for locale in C en_US.UTF-8; do
    last="$(LC_ALL="$locale" printf '%s\n' "$dir"/*.conf "$dir"/*.conf.age | sed 's|.*/||' | LC_ALL="$locale" sort | tail -n 1)"
    [ "$last" = z-defaults.conf ] || fail "LC_ALL=$locale sorts $last after z-defaults.conf"
  done
}
