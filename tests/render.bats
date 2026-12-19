#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'

# Render the config template non-interactively; the ephemeral banner goes to
# stderr, so stdout is the YAML chezmoi would write. $1 is the source root
# (default: repo's).
# The empty profile override makes it the fresh-machine path on any host: an applied
# config would otherwise win, and --config keeps this render off the operator's.
config_render() {
  local src="${1:-$REPO_ROOT/home}" xdg="$BATS_TEST_TMPDIR/xdg"
  mkdir -p "$xdg/chezmoi"
  XDG_CONFIG_HOME="$xdg" chezmoi --config "$(render_config)" --source "$src" execute-template --init \
    --override-data '{"profile":{"name":""}}' -f "$src/.chezmoi.yaml.tmpl" </dev/null
}

# The host key helper, given the machine id in DOTFILES_MACHINE_ID.
host_key() {
  chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --init \
    '{{ includeTemplate "base/helpers/host-id" (dict "root" .) }}'
}

# A scratch source tree for config renders: the config template, its template
# directory, and the static data the template reads directly. Prints its path;
# the caller appends host entries or replaces the copied profile folders.
config_src() {
  local src="$BATS_TEST_TMPDIR/src"
  mkdir -p "$src/.chezmoidata"
  cp "$REPO_ROOT/home/.chezmoi.yaml.tmpl" "$src/"
  cp "$REPO_ROOT/home/.chezmoidata/distros.toml" "$src/.chezmoidata/"
  cp "$REPO_ROOT/home/.chezmoidata/hosts.toml" "$src/.chezmoidata/"
  ln -sfn "$REPO_ROOT/home/.chezmoitemplates" "$src/.chezmoitemplates"
  ln -sfn "$REPO_ROOT/home/.chezmoidata/ai" "$src/.chezmoidata/ai"
  ln -sfn "$REPO_ROOT/home/.profiles" "$src/.profiles"
  printf '%s\n' "$src"
}

# The same tree with $DOTFILES_MACHINE_ID's key registered against the profile
# name and the extra [hosts.<key>] lines the caller passes. Prints the source
# root.
registered_src() {
  local src key
  src="$(config_src)"
  key="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  {
    printf '\n[hosts.%s]\nlabel = "fixture-laptop"\nprofile = %s\n' "$key" "${1:-'"minimal"'}"
    printf '%s\n' "${2:-}"
  } >>"$src/.chezmoidata/hosts.toml"
  printf '%s\n' "$src"
}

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

# A chezmoi call is the word at the start of a command slot, so this matches
# `chezmoi init` and `run chezmoi data` but not a fixture's $bin/chezmoi stub,
# `command -v chezmoi`, or a message that names the tool. A call nested in
# `$(...)`, backticks, or a `bash -c`/`sh -c` payload counts too; the `$(` and
# backtick openers only match where a command can start, so a fixture string
# such as `czs=cd $(chezmoi source-path)` stays data. The slots are character
# classes rather than \b: BSD grep does not compile \b in an ERE, and a pattern it
# cannot compile matches nothing, which would let this guard pass forever.
chezmoi_calls() {
  grep -nE '((bash|sh|zsh|dash)[[:space:]]+-c[[:space:]]+.*chezmoi([[:space:]]|$))|(^[[:space:]]*(([|;&(]|[[:alnum:]_]+=[^[:space:]]*)[[:space:]]*)*(\$\( ?|`)?(chezmoi|run[[:space:]]+chezmoi)([[:space:]]|$))|(^|[[:space:]])(\(|`)(chezmoi|run[[:space:]]+chezmoi)([[:space:]]|$)' "$@" \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'
}

@test "every test chezmoi invocation names a config file" {
  local hits
  # A call without --config reads the operator's ~/.config/chezmoi, runs its hooks
  # and fetches its externals, so the suite would stop being about this source tree.
  hits="$(chezmoi_calls "$REPO_ROOT"/tests/*.bats "$REPO_ROOT"/tests/helper.bash \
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

# The target state chezmoi computes for this source tree: every managed target
# path, one per line, against a scratch home instead of $HOME. The override
# defaults to the always-on harnesses; a caller that gates on more passes its own.
managed_targets() {
  local cfg="$BATS_TEST_TMPDIR/targets-chezmoi.yaml" override="${1:-}"
  [ -n "$override" ] || override='{"toolchains":{"ai":true,"claude":true,"pi":true}}'
  # The rendered hooks block really runs on managed and its OS init step installs
  # tooling, so it goes with the cacheDir. The agent trees are gated per harness.
  # The config does not depend on the override, so repeat walks in one test share it.
  # Externals stay out of the listing, and --refresh-externals=never keeps the
  # walk off the network: excluding them alone still refreshes every
  # .chezmoiexternal archive to list the targets they contribute, which no
  # target-state assertion here reads.
  [ -s "$cfg" ] || config_render | sed '/^cacheDir:/d;/^hooks:$/,/\.init\.sh"$/d' >"$cfg"
  chezmoi --config "$cfg" --source "$REPO_ROOT" --destination "$BATS_TEST_TMPDIR/targets-home" \
    --override-data "$override" managed --exclude=externals --refresh-externals=never "${@:2}"
}

# bats test_tags=slow
@test "every role agent file under an exact harness tree reaches the target state" {
  local targets role src target pi=0 claude=0
  targets="$(managed_targets)" || fail "chezmoi managed failed: $targets"
  while IFS= read -r role; do
    # A harness has no agent file for every role (pi's main session is
    # APPEND_SYSTEM.md), so each tree's sources say which targets must exist: a
    # nested .chezmoiignore re-including the roster by name may not drop one.
    for src in \
      "home/private_dot_config/claude/exact_agents/$role.md.tmpl:.config/claude/agents/$role.md" \
      "home/private_dot_config/exact_pi/exact_agent/exact_agents/$role.md.tmpl:.config/pi/agent/agents/$role.md"; do
      [ -f "$REPO_ROOT/${src%%:*}" ] || continue
      target="${src##*:}"
      grep -qxF "$target" <<<"$targets" || fail "the target state hides the managed role file $target"
      case "$target" in
        .config/pi/*) pi=$((pi + 1)) ;;
        *) claude=$((claude + 1)) ;;
      esac
    done
  done < <(python3 -c 'import sys, tomllib
print("\n".join(sorted(tomllib.load(open(sys.argv[1], "rb"))["ai"]["roles"])))' \
    "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")
  [ "$pi" -gt 0 ] && [ "$claude" -gt 0 ] || fail "the role agent trees were not enumerated"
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
@test "roles, agent frontmatter and the account catalog hold their shared invariants" {
  local out="$BATS_TEST_TMPDIR/frontmatter" role file manifest="$BATS_TEST_TMPDIR/frontmatter.tsv"
  mkdir -p "$out"
  : >"$manifest"
  # The roster comes from the shared data, never a list repeated here.
  local roles accounts data
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  [ -n "$roles" ] || fail "roles.toml carries no roles"
  accounts="$(python3 -c '
import json, sys, tomllib
print(json.dumps(tomllib.load(open(sys.argv[1], "rb"))["ai"]["account_order"]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  data="{\"host\":{\"ai_accounts\":$accounts},\"toolchains\":{\"claude\":true,\"pi\":true,\"agy\":true}}"

  # A host that lists every account, so each file is a whole agent file. pi has no
  # orchestrator file: the main session is the orchestrator.
  for role in $roles; do
    file="$out/claude-$role.md"
    render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/${role}.md.tmpl" "$file" "$data"
    printf 'claude\t%s\t%s\n' "$role" "$file" >>"$manifest"
    if [ "$role" = orchestrator ]; then continue; fi
    file="$out/pi-$role.md"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" "$data"
    printf 'pi\t%s\t%s\n' "$role" "$file" >>"$manifest"
  done

  python3 - "$REPO_ROOT" "$manifest" "$HOME" <<'PY'
import pathlib, re, sys, tomllib

root, manifest, home = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
npm_root = f"{home}/.config/pi/agent/npm/node_modules"
ai = root / "home/.chezmoidata/ai"
roles = tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"]
mcp = tomllib.loads((ai / "mcp.toml").read_text())["ai"]["mcp"]["servers"]
libraries = tomllib.loads((ai / "libraries.toml").read_text())["ai"]["libraries"]
libs, repositories = libraries["skills"], libraries["repositories"]
pi = tomllib.loads((ai / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]

shared_skills = {s for lib in libs.values() for s in lib.get("include", [])}
DELEGATION = {"subagent", "Agent", "task"}
WEB = {"web_search", "fetch_content", "get_search_content", "source_check", "web_enable", "WebSearch", "WebFetch"}
WRITE = {"edit", "write", "Edit", "Write", "Bash", "bash", "Shell", "NotebookEdit", "codemode"}
# Only the writer role touches files or runs commands; every other child is read-only.
WRITERS = {"worker"}
ROLE_FILES = {
    "claude": "home/private_dot_config/claude/exact_agents/{role}.md.tmpl",
    "pi": "home/private_dot_config/exact_pi/exact_agent/exact_agents/{role}.md.tmpl",
}
problems = []


def extension(entry):
    """An npm-root entry: a plain path, or library:<name>/<path> resolved through
    that library's pi package the way the role templates resolve it. A reference
    that does not resolve is a failure, never a silently different path."""
    if not entry.startswith("library:"):
        return f"{npm_root}/{entry}"
    name, _, rest = entry.removeprefix("library:").partition("/")
    package = repositories.get(name, {}).get("pi_package")
    if not package or not rest:
        raise SystemExit(f"role_extensions entry {entry} names no library pi_package")
    return f"{npm_root}/{package.removeprefix('npm:')}/{rest}"


def list_field(path, key):
    """The frontmatter entry for key, a comma list or a YAML block list."""
    started, entries = False, None
    for line in pathlib.Path(path).read_text().splitlines():
        if line.strip() == "---":
            if started:
                break
            started = True
        elif not started:
            continue
        elif entries is None and line.startswith(key + ":"):
            rest = line[len(key) + 1:].strip()
            entries = [] if rest in ("", "[]") else [t.strip() for t in rest.split(",") if t.strip()]
        elif entries is not None and line.startswith("  - "):
            entries.append(line[4:].strip())
        elif entries is not None and line.strip():
            break
    return entries


def declared_tools(src):
    """The literal tools list the wrapper hands its harness partial; None when
    the wrapper names none, which is the manager's deny-the-web-verbs form."""
    m = re.search(r'"tools"\s+\(list((?:\s+"[^"]*")+)\)', pathlib.Path(src).read_text())
    return [t[1:-1] for t in re.findall(r'"[^"]*"', m.group(1))] if m else None


# A worker role without a key here renders no extensions at all, and nothing about
# that failure is visible in the output, so a new role must fail this instead.
missing = sorted(set(roles) - {"orchestrator"} - set(pi.get("role_extensions", {})))
if missing:
    problems.append(f"roles with no role_extensions key: {', '.join(missing)}")
for role, rd in roles.items():
    if "tools" in rd:
        problems.append(f"{role} declares tools in data; the list is literal in the agent file")
    problems += [f"{role} references unknown skill {s}" for s in rd.get("skills", []) if s != "*" and s not in shared_skills]
    problems += [f"{role} references unknown MCP {m}" for m in rd.get("mcps", []) if m not in mcp]

# Every rendered file is the grant: its tools are the list written literally in
# that role's own template, and its extensions are the role's own absolute entries.
for row in pathlib.Path(manifest).read_text().splitlines():
    harness, role, path = row.split("\t")
    where = f"{harness}/{role}"
    src = root / ROLE_FILES[harness].format(role=role)
    tools = list_field(path, "tools") or []
    declared = declared_tools(src)
    if declared is None:
        # The manager IS Claude's main session, where a tools: allowlist would strip
        # Agent and end delegation, so it denies the axes it must not reach instead.
        denied = {t.lower() for t in (list_field(path, "disallowedTools") or [])}
        if not {"websearch", "webfetch"} <= denied:
            problems.append(f"{where}: manager mode does not deny the web verbs: {sorted(denied)}")
    else:
        if not declared:
            problems.append(f"{where}: {src.name} writes no literal tools list")
        if sorted(tools) != sorted(declared):
            problems.append(f"{where}: tools {tools} != literal {declared}")
        if role not in WRITERS and WRITE & set(tools):
            problems.append(f"{where}: a read-only role grants {sorted(WRITE & set(tools))}")
        # A role's memory and code tools follow the MCPs it declares.
        for server, marker in (("engram", "mem_"), ("codegraph", "codegraph")):
            granted = [t for t in tools if marker in t]
            if (server in roles[role].get("mcps", [])) != bool(granted):
                problems.append(f"{where}: {server} tools {granted} do not follow the declared mcps")
    if DELEGATION & set(tools):
        problems.append(f"{where}: a child role grants delegation: {sorted(DELEGATION & set(tools))}")
    if role != "researcher" and WEB & set(tools):
        problems.append(f"{where}: only the researcher reaches the web: {sorted(WEB & set(tools))}")
    if harness == "claude":
        continue
    exts = list_field(path, "extensions")
    want = [extension(e) for e in pi.get("role_extensions", {}).get(role, [])]
    if exts is None:
        problems.append(f"{where}: no extensions: key, so pi-subagents loads every ambient extension")
    elif exts != want:
        problems.append(f"{where}: extensions {exts} != granted {want}")

if problems:
    sys.exit("\n".join(problems))
PY
}

# A mapping is a whole roster: a role missing from one harness's file renders an
# agent with no model, and a key the roster does not carry is a typo the templates
# would render as if it were a role.
@test "every harness mapping names exactly the roles in ai.roles" {
  python3 - "$REPO_ROOT/home/.chezmoidata/ai" <<'PY' || fail "a harness mapping's role set is not ai.roles"
import pathlib, sys, tomllib

ai = pathlib.Path(sys.argv[1])
roles = set(tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"])
claude = tomllib.loads((ai / "agents/claude.toml").read_text())["ai"]["agents"]["claude"]
agy = tomllib.loads((ai / "agents/agy.toml").read_text())["ai"]["agents"]["agy"]
codex = tomllib.loads((ai / "agents/codex.toml").read_text())["ai"]["agents"]["codex"]
pi = tomllib.loads((ai / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]

mappings = {"claude.roles": claude["roles"], "agy.roles": agy["roles"], "codex.roles": codex["roles"], "pi.roles": pi["roles"]}
mappings.update({f"pi.presets.{n}": m for n, m in pi.get("presets", {}).items()})
problems = []
if not pi.get("presets"):
    problems.append("ai.agents.pi carries no presets")
for name, mapping in mappings.items():
    missing, extra = sorted(roles - set(mapping)), sorted(set(mapping) - roles)
    if missing:
        problems.append(f"{name} is missing {', '.join(missing)}")
    if extra:
        problems.append(f"{name} names no role: {', '.join(extra)}")
if problems:
    sys.exit("\n".join(problems))
PY
}

# pi runs `<account>/<model-id>`, so a mapping names an account the host can buy
# and an id that account's own whitelist carries. The whitelist is the data, not
# the mapping: a model the account does not serve is a turn that dies at launch.
@test "every pi model is one its account serves" {
  python3 - "$REPO_ROOT/home/.chezmoidata/ai" <<'PY' || fail "a pi mapping names a model its account does not serve"
import pathlib, sys, tomllib

ai = pathlib.Path(sys.argv[1])
providers = tomllib.loads((ai / "models.toml").read_text())["ai"]["providers"]
pi = tomllib.loads((ai / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]
mappings = {"pi.roles": pi["roles"]}
mappings.update({f"pi.presets.{n}": m for n, m in pi.get("presets", {}).items()})
problems = []
for name, mapping in mappings.items():
    for role, spec in mapping.items():
        account, _, model = spec.get("model", "").partition("/")
        if not model:
            problems.append(f"{name}.{role}: {spec.get('model')!r} is not <account>/<id>")
            continue
        account_spec = providers.get(account)
        if account_spec is None:
            problems.append(f"{name}.{role}: {account!r} is no ai.providers account")
            continue
        if account_spec.get("claude_only"):
            problems.append(f"{name}.{role}: {account!r} is claude_only, so pi must never replay it")
            continue
        # An openai-compatible account declares its ids as tables, everyone else as
        # enabled_models; both are the whitelist.
        served = set(account_spec.get("enabled_models", [])) | {m["id"] for m in account_spec.get("models", [])}
        if not served:
            problems.append(f"{name}.{role}: {account} serves no model at all")
        elif model not in served:
            problems.append(f"{name}.{role}: {account} does not serve {model!r}, it serves {sorted(served)}")
if problems:
    sys.exit("\n".join(problems))
PY
}

# The effort vocabulary is per harness: claude's own levels are the five it
# documents, and agy's the six its --effort flag accepts on 1.6.1.
@test "every effort is one its harness accepts" {
  python3 - "$REPO_ROOT/home/.chezmoidata/ai" <<'PY' || fail "a mapping states an effort its harness does not accept"
import pathlib, sys, tomllib

EFFORTS = {"off", "minimal", "low", "medium", "high", "xhigh", "max"}
CLAUDE_EFFORTS = {"low", "medium", "high", "xhigh", "max"}
AGY_EFFORTS = {"none", "low", "medium", "high", "xhigh", "max"}
# codex's reasoning-effort ladder is the one its bundled catalog offers; its
# models are the slugs that catalog carries.
CODEX_EFFORTS = {"minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"}
ai = pathlib.Path(sys.argv[1])
claude = tomllib.loads((ai / "agents/claude.toml").read_text())["ai"]["agents"]["claude"]
agy = tomllib.loads((ai / "agents/agy.toml").read_text())["ai"]["agents"]["agy"]
codex = tomllib.loads((ai / "agents/codex.toml").read_text())["ai"]["agents"]["codex"]
pi = tomllib.loads((ai / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]
models = tomllib.loads((ai / "models.toml").read_text())["ai"]
model_efforts = {
    f"{acct}/{m['id']}": set(m["efforts"])
    for acct, p in models.get("providers", {}).items()
    for m in p.get("models", [])
    if "efforts" in m
}
pi_mappings = {"pi.roles": pi["roles"]}
pi_mappings.update({f"pi.presets.{n}": m for n, m in pi.get("presets", {}).items()})

problems = []
for name, mapping in pi_mappings.items():
    for role, spec in mapping.items():
        if spec.get("effort") not in EFFORTS:
            problems.append(f"{name}.{role}: effort {spec.get('effort')!r} is not one of {sorted(EFFORTS)}")
        allowed = model_efforts.get(spec.get("model"))
        if allowed is not None and spec.get("effort") not in allowed:
            problems.append(f"{name}.{role}: effort {spec.get('effort')!r} not in {spec['model']} ladder {sorted(allowed)}")
for role, spec in claude["roles"].items():
    if spec.get("effort") not in CLAUDE_EFFORTS:
        problems.append(f"claude.roles.{role}: effort {spec.get('effort')!r} is not one of {sorted(CLAUDE_EFFORTS)}")
agy_models = set(agy.get("models", []))
if not agy_models:
    problems.append("ai.agents.agy.models is empty: list what `paseo provider models antigravity` prints")
for role, spec in agy["roles"].items():
    if spec.get("model") not in agy_models:
        problems.append(f"agy.roles.{role}: {spec.get('model')!r} is not in ai.agents.agy.models")
    if spec.get("effort") not in AGY_EFFORTS:
        problems.append(f"agy.roles.{role}: effort {spec.get('effort')!r} is not one of {sorted(AGY_EFFORTS)}")
codex_models = set(codex.get("models", []))
if not codex_models:
    problems.append("ai.agents.codex.models is empty: list the slugs codex's bundled catalog carries")
for role, spec in codex["roles"].items():
    if spec.get("model") not in codex_models:
        problems.append(f"codex.roles.{role}: {spec.get('model')!r} is not in ai.agents.codex.models")
    if spec.get("effort") not in CODEX_EFFORTS:
        problems.append(f"codex.roles.{role}: effort {spec.get('effort')!r} is not one of {sorted(CODEX_EFFORTS)}")
if problems:
    sys.exit("\n".join(problems))
PY
}

# runs_on crosses harnesses and states one of the three this repo ships, so a
# renamed harness fails here instead of rendering a row nothing can start.
@test "every runs_on entry is a harness this repo ships" {
  python3 - "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" <<'PY' || fail "a role's runs_on names a harness this repo does not ship"
import sys, tomllib

HARNESSES = {"claude", "pi", "agy", "codex"}
roles = tomllib.loads(open(sys.argv[1]).read())["ai"]["roles"]
problems = []
for role, rd in roles.items():
    runs_on = rd.get("runs_on")
    if not runs_on:
        problems.append(f"roles.{role} states no runs_on")
        continue
    unknown = [h for h in runs_on if h not in HARNESSES]
    if unknown:
        problems.append(f"roles.{role}.runs_on names {unknown}, want a subset of {sorted(HARNESSES)}")
    if len(set(runs_on)) != len(runs_on):
        problems.append(f"roles.{role}.runs_on repeats a harness: {runs_on}")
if problems:
    sys.exit("\n".join(problems))
PY
}

# pi's baseline is derived, never configured: the default mapping when the host
# lists every account it names, else the first preset `preset_order` names that the
# host lists whole, else nothing.
@test "pi's baseline is the default mapping, else the first preset the host can run whole" {
  local out="$BATS_TEST_TMPDIR/pi-baseline" name accounts data
  mkdir -p "$out"
  local presets="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl"

  for name in cedar birch; do
    accounts="$(python3 -c '
import json, sys, tomllib
print(json.dumps(tomllib.load(open(sys.argv[1], "rb")).get("ai_accounts", [])))' "$REPO_ROOT/home/.profiles/$name/profile.toml")"
    data="{\"host\":{\"ai_accounts\":$accounts},\"toolchains\":{\"pi\":true,\"claude\":false,\"agy\":false}}"
    render_with_data "$presets" "$out/$name.json" "$data"
  done

  # cedar lists every account the default mapping names, so it wins and every other
  # mapping it can run whole keeps its own name.
  jq -e 'keys == ["cloud","default","home-ai"]
    and .default.orchestrator == "opencode-go/deepseek-v4.1-flash:high"' "$out/cedar.json" >/dev/null \
    || fail "the cedar host's baseline is not the default mapping: $(jq -c . "$out/cedar.json")"
  # birch cannot run the default mapping, so `fast` — first in preset_order — becomes
  # its baseline, and `default` carries it.
  jq -e 'keys == ["copilot","cursor","default"]
    and .default.orchestrator == "github-copilot/gpt-6.2-sol:high"
    and .default.reviewer == "github-copilot/claude-sonnet-5.5:high"' "$out/birch.json" >/dev/null \
    || fail "the birch host's baseline is not the fast preset: $(jq -c . "$out/birch.json")"
  # The preset the baseline came from is not listed again under its own name: two
  # entries on one mapping read as ambiguous, and an ambiguous match stamps no
  # subagent route at all.
  jq -e '(.default as $d | [to_entries[] | select(.key != "default") | select(.value == $d)] | length) == 0' "$out/birch.json" >/dev/null \
    || fail "a preset duplicates the derived default: $(jq -c '[to_entries[] | {(.key): .value.orchestrator}]' "$out/birch.json")"

  # A host that lists one preset's accounts exactly gets that preset as its single
  # entry, under `default` only.
  render_with_data "$presets" "$out/one.json" '{"host":{"ai_accounts":["github-copilot"]},"toolchains":{"pi":true}}'
  jq -e 'keys == ["default"] and .default.orchestrator == "github-copilot/gpt-6.2-sol:high"' "$out/one.json" >/dev/null \
    || fail "a host that lists one preset whole lists it twice: $(jq -c . "$out/one.json")"

  # No account is no baseline: an empty table, never a guess.
  render_with_data "$presets" "$out/none.json" '{"host":{"ai_accounts":[]},"toolchains":{"pi":true}}'
  jq -e '. == {}' "$out/none.json" >/dev/null || fail "a host with no account derived a baseline: $(jq -c . "$out/none.json")"

  # preset_order is the only preference there is, so a name it states that is not a
  # preset, or a preset it forgets, would silently drop that fallback.
  python3 - "$REPO_ROOT" <<'PY' || fail "preset_order and the presets are not the same set"
import pathlib, sys, tomllib
pi = tomllib.loads((pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai/agents/pi.toml").read_text())["ai"]["agents"]["pi"]
order, presets = pi.get("preset_order", []), set(pi.get("presets", {}))
if set(order) != presets or len(order) != len(presets):
    sys.exit(f"preset_order {order} does not name each preset once: {sorted(presets)}")
PY
}

# One field of a rendered ship role-table row: $1 file, $2 role, $3 column (1
# role, 2 harness, 3 model, 4 effort), backticks stripped.
ship_row() {
  awk -F'|' -v role="$2" -v n="$3" '
    $2 == " `" role "` " { f = $(n + 1); gsub(/^[ \t]+|[ \t]+$/, "", f); gsub(/`/, "", f); print f }' "$1"
}

# A role is one row, and the row is the route: harness from runs_on, model and
# effort from that harness's own table — every harness states both.
# bats test_tags=slow
@test "the ship table is role, harness, model and effort for every harness" {
  local file="$BATS_TEST_TMPDIR/ship-table.md" rows roster
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" \
    '{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"claude":true,"pi":true,"agy":true}}'

  grep -qxF '| role | harness | model | effort |' "$file" \
    || fail "the ship table is not role|harness|model|effort: $(grep '^| role' "$file")"
  rows="$(grep -cE '^\| `[a-z]+` \|' "$file")"
  roster="$(python3 -c 'import sys,tomllib; print(len(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"]))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  [ "$rows" = "$roster" ] || fail "the ship table has $rows role rows, the roster has $roster"
  ! grep -E '^\| `' "$file" | grep -qE 'Cap|surface|-thread|-nogh' \
    || fail "a ship row still carries a retired column or flag: $(grep -E '^\| `' "$file")"

  # runs_on puts the reviewer on agy here: the row carries agy's own model and
  # effort, and the spawn passes both.
  agy_reviewer="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["ai"]["agents"]["agy"]["roles"]["reviewer"]["model"])' "$REPO_ROOT/home/.chezmoidata/ai/agents/agy.toml")"
  agy_effort="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["ai"]["agents"]["agy"]["roles"]["reviewer"]["effort"])' "$REPO_ROOT/home/.chezmoidata/ai/agents/agy.toml")"
  [ "$(ship_row "$file" reviewer 2)" = agy ] || fail "the reviewer row is not its agy route: $(grep '^| `reviewer`' "$file")"
  [ "$(ship_row "$file" reviewer 3)" = "$agy_reviewer" ] || fail "the reviewer row is not agy's model for the role: $(grep '^| `reviewer`' "$file")"
  [ "$(ship_row "$file" reviewer 4)" = "$agy_effort" ] || fail "the reviewer row is not agy's effort for the role: $(grep '^| `reviewer`' "$file")"
  [ "$(ship_row "$file" orchestrator 2)" = claude ] || fail "the orchestrator row is not its claude route: $(grep '^| `orchestrator`' "$file")"

  # The override names a harness, never a model: an alias has nothing here to
  # resolve it.
  grep -qF 'reviewer=claude' "$file" || fail "the harness-shaped override example is gone"
  grep -qF 'reviewer=opus' "$file" || fail "the refused alias override is not named"
  grep -qF 'A name is a harness and never a model' "$file" || fail "the override rule is not stated"

  # The read rule is three lines: the same harness reads as a subagent, a
  # cross-harness read with an app is a thread on that lane, and otherwise the
  # unreachable lane is named and the read happens in this session.
  grep -qF 'read it as a native subagent' "$file" || fail "the read rule does not cover the same-harness lane"
  grep -qF 'start a thread on the first harness of `runs_on` this host installs' "$file" \
    || fail "the read rule does not cover the cross-harness lane"
  grep -qF 'perform the read in this session' "$file" \
    || fail "the read rule does not fall back to this session"
  grep -qF 'always threads' "$file" || fail "writes and cold diffs are not always threads"
}

# Each harness's file carries its host's own model: the claude file an opus id
# and its effort, the pi file an account/model; a host with no account states
# no model at all.
# Each agent template is its own chezmoi render: a per-file subprocess loop that
# exceeds the fast budget share, so it runs in the full suite only.
# bats test_tags=slow
@test "agent files render the model each host can run" {
  local out="$BATS_TEST_TMPDIR/agents" f name data settings case_name entry
  mkdir -p "$out/cedar"
  local accounts_data='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"claude":true,"pi":true,"agy":true}}'

  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/worker.md.tmpl" "$out/cedar/worker.md" "$accounts_data"
  grep -Fqx 'model: home-ai/coder' "$out/cedar/worker.md" \
    || fail "the pi worker is not the default mapping's lane: $(grep '^model:' "$out/cedar/worker.md")"
  grep -Fqx 'thinking: "medium"' "$out/cedar/worker.md" || fail "the pi worker lost its effort"

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/orchestrator.md.tmpl" "$out/cedar/orchestrator.md" "$accounts_data"
  grep -Fqx 'model: claude-opus-5-5' "$out/cedar/orchestrator.md" \
    || fail "the claude orchestrator is not its claude key: $(grep '^model:' "$out/cedar/orchestrator.md")"
  grep -Fqx 'effort: medium' "$out/cedar/orchestrator.md" || fail "the claude orchestrator lost its effort"

  local -a cases=(
    'minimal|{"host":{"ai_accounts":[]},"toolchains":{"claude":false,"pi":false,"agy":false}}'
    'noaccounts|{"host":{"ai_accounts":[]},"toolchains":{"pi":true,"claude":false,"agy":false}}'
  )
  for entry in "${cases[@]}"; do
    case_name="${entry%%|*}"
    data="${entry#*|}"
    mkdir -p "$out/$case_name"
    if [ "$case_name" = minimal ]; then
      for f in "$REPO_ROOT/home/private_dot_config/claude/exact_agents"/*.md.tmpl \
        "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents"/*.md.tmpl; do
        name="$out/$case_name/$(basename "$(dirname "$f")")-$(basename "$f")"
        render_with_data "$f" "$name" "$data" || fail "a minimal host failed to render $(basename "$f")"
        ! grep -qE '^(model|thinking|effort):' "$name" || fail "a minimal host names a model: $(basename "$f")"
      done
      render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl" "$out/$case_name/presets.json" "$data"
      jq -e '. == {}' "$out/$case_name/presets.json" >/dev/null || fail "a minimal host renders a preset: $(jq -c . "$out/$case_name/presets.json")"
    else
      for f in "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents"/*.md.tmpl; do
        name="$out/$case_name/$(basename "$f")"
        render_with_data "$f" "$name" "$data"
        ! grep -qE '^(model|thinking):' "$name" || fail "a pi file names a model on a host with no accounts: $(basename "$f")"
      done
      render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/orchestrator.md.tmpl" "$out/$case_name/orchestrator.md" \
        '{"host":{"ai_accounts":[]},"toolchains":{"pi":true,"claude":true,"agy":false}}'
      grep -Fq -- '- **worker** (claude)' "$out/$case_name/orchestrator.md" \
        || fail "the orchestrator roster did not fall back to claude when pi has no accounts: $(grep '\*\*worker\*\*' "$out/$case_name/orchestrator.md")"
    fi

    for settings in "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
      "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json"; do
      if [ "$case_name" = minimal ] || [[ "$settings" == *exact_pi/exact_agent* ]]; then
        name="$out/$case_name/$(basename "$(dirname "$settings")")-settings.json"
        render_modify_with_stdin "$settings" '' "$name" "$data" || fail "a host with no accounts failed to render $(basename "$settings")"
        jq -e '(has("defaultProvider") or has("defaultModel") or has("defaultThinkingLevel")) | not' "$name" >/dev/null \
          || fail "$(basename "$settings") states a default the host cannot run: $(jq -c '{defaultProvider,defaultModel,defaultThinkingLevel}' "$name")"
      fi
    done
  done
}

# bats test_tags=slow
# The skill itself names no ports any more: the one rendered file carries them,
# and each adapter owns its daemon-start refusal and its schema route.
# bats test_tags=slow
@test "the ship skill's rendered config names both app ports and each adapter refuses with its start command" {
  local ship="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship" file="$BATS_TEST_TMPDIR/ship-config.env" paseo bb
  render_with_data "$ship/config.env.tmpl" "$file"
  paseo="$(chezmoi_data -r '.ai.apps.paseo.port')"
  bb="$(chezmoi_data -r '.ai.apps.bb.port')"
  [ "$paseo" != null ] && [ "$bb" != null ] || fail "ai/apps.toml names no app ports"
  grep -Fq "SHIP_PASEO_PORT:=$paseo" "$file" || fail "the rendered config.env does not name Paseo's port $paseo: $(cat "$file")"
  grep -Fq "SHIP_BB_PORT:=$bb" "$file" || fail "the rendered config.env does not name bb's port $bb: $(cat "$file")"

  # Each no-daemon refusal prints a start command: Paseo's is confirmed against its
  # CLI, bb's is whatever `bb --help` names rather than a guessed verb.
  grep -Fq 'paseo daemon start' "$ship/scripts/apps/executable_paseo.sh" \
    || fail "the paseo adapter does not print Paseo's start command"
  grep -Fq 'bb --help' "$ship/scripts/apps/executable_bb.sh" \
    || fail "the bb adapter does not point at the verb bb --help names"

  # Paseo takes the schema natively; bb has no such flag and folds it into the prompt.
  grep -Fq -- '--output-schema' "$ship/scripts/apps/executable_paseo.sh" \
    || fail "the paseo adapter does not attach the output schema"
  grep -Fq 'Reply with exactly this JSON' "$ship/scripts/apps/executable_bb.sh" \
    || fail "the bb adapter does not fold the schema into the prompt"
}

@test "the ship prompt carries the ship-app route flags, the verdict schema, the gate, the repair branch and the draft PR" {
  local file="$BATS_TEST_TMPDIR/ship-route.md" tmpl="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" limit
  # A pi-only host whose derived baseline is `fast`: every row is a pi mapping, so
  # each names the model id and the thinking level the spawn passes.
  render_with_data "$tmpl" "$file" \
    '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'

  # A pi row splits into the flags it becomes: provider-qualified model id,
  # thinking level. The spawn passes both, so a row is never optional.
  [ "$(ship_row "$file" orchestrator 3)" = github-copilot/gpt-6.2-sol ] \
    || fail "the orchestrator row is not the pi mapping's model id: $(grep '^| `orchestrator`' "$file")"
  [ "$(ship_row "$file" orchestrator 4)" = high ] \
    || fail "the orchestrator row is not the pi mapping's thinking level: $(grep '^| `orchestrator`' "$file")"
  [ "$(ship_row "$file" reviewer 3)" = github-copilot/claude-sonnet-5.5 ] \
    || fail "the reviewer row is not the pi mapping's model id: $(grep '^| `reviewer`' "$file")"
  [ "$(ship_row "$file" reviewer 4)" = high ] \
    || fail "the reviewer row is not the pi mapping's thinking level: $(grep '^| `reviewer`' "$file")"

  # The start is one assembled dispatcher call carrying the row's route, with
  # the ticket's branch <feature>/<NN> riding the --ticket it is passed.
  grep -qF -- 'ship-app spawn --role <role> --ticket <file> --spec <file>' "$file" \
    || fail "the spawn is not the assembled form: $(grep -n 'ship-app spawn' "$file")"
  grep -qF -- '--harness <harness> --model <model> --effort <effort>' "$file" \
    || fail "the spawn does not carry the route flags: $(grep -n 'ship-app spawn' "$file")"
  grep -qF "on the ticket's branch — \`<feature>/<NN>\`" "$file" \
    || fail "the spawn does not name the ticket's branch"

  # The verdicts arrive in the schema rather than in prose.
  grep -qF -- '--schema-file' "$file" || fail "no thread gets an output schema"
  grep -qF 'treat it as a block' "$file" \
    || fail "an ignored schema is not treated as a block"

  # The orchestrator gates, repairs on a branch of its own and PRs.
  grep -qF '( cd <gate worktree> && <gate command> ); status=$?' "$file" \
    || fail "the orchestrator does not run the gate and keep its status"
  grep -qF 'git worktree remove <path>' "$file" || fail "the verdict worktrees are not removed"
  # The forced removal is gone: what will not come off cleanly is reported, never forced.
  ! grep -qF 'git worktree remove --force <gate worktree>' "$file" \
    || fail "the gate worktree removal is forced again: $(grep -n 'remove --force' "$file")"
  grep -qF '<feature>/<NN>-r1' "$file" || fail 'a repair does not branch <feature>/<NN>-r1'
  grep -qF 'git merge --abort' "$file" || fail "a merge conflict leaves the tree dirty"
  grep -qF 'gh pr create --draft --base <base> --head <branch>' "$file" \
    || fail "the PR step is not the exact draft command"
  grep -qF 'never pushes, rewrites history' "$file" \
    || fail "the worker prompt disagrees with the worker brief on pushing and history"

  # The worker runs the declared gate in its own worktree, and its run is
  # evidence: the verdict is the orchestrator's gate on the merged tree.
  grep -qF 'declared gate in its worktree before reporting done' "$file" \
    || fail "the worker does not run the declared gate: $(grep -n 'gate' "$file")"
  grep -qF 'gate run is evidence, not the verdict' "$file" \
    || fail "the worker's gate run is not named as evidence"
  grep -qF 'the one you run once on the merged tree' "$file" \
    || fail "the merged-tree gate is not kept as the verdict"
  ! grep -qF 'because a worktree cannot run the full gate' "$file" \
    || fail "the old worktree-cannot-gate rule survived: $(grep -n 'cannot run the full gate' "$file")"
  grep -qF 'gh auth status' "$file" || fail "preflight does not check gh auth"

  # The waits, the read-backs and the cleanup ride the dispatcher, never an app CLI.
  grep -qF 'ship-app wait <id> --timeout <seconds>' "$file" || fail "the wait takes no remaining budget"
  grep -qF 'ship-app delete <id>' "$file" || fail "a run's threads are never deleted"
  ! grep -qE 'paseo (run|wait|logs|stop|delete|ls|inspect|daemon|status)' "$file" \
    || fail "the skill still runs a paseo command: $(grep -n 'paseo ' "$file")"
  ! grep -qF 'bb thread' "$file" || fail "the skill still runs a bb command: $(grep -n 'bb thread' "$file")"
  ! grep -qF 'bb --help' "$file" || fail "the skill still fills a table from bb --help: $(grep -n 'bb --help' "$file")"

  # The git steps stay in the forms the sandbox guard allows: nothing bypasses the
  # hooks and nothing discards work.
  ! grep -qF 'core.hooksPath' "$file" || fail "a git step bypasses the hooks: $(grep -n 'core.hooksPath' "$file")"
  ! grep -qF 'branch -D' "$file" || fail "a git step discards a branch: $(grep -n 'branch -D' "$file")"
  ! grep -qF 'worktree prune' "$file" || fail "a git step prunes worktrees behind the report: $(grep -n 'worktree prune' "$file")"

  # A local tracker is uncommitted, so its text travels in the prompt: the ticket
  # and its criteria to the worker and the checker, the spec to the reviewer.
  grep -qF 'the prompt is the source' "$file" || fail "a local tracker's text has no stated source"
  grep -qF 'paste the ticket' "$file" || fail "a local tracker's ticket is not pasted in"
  grep -qF "the spec's text into the reviewer's" "$file" || fail "the spec is not pasted for the reviewer"

  # The per-run override names a harness: the row then supplies the model and the
  # effort from that harness's own table, and an alias has nothing to resolve it.
  grep -qF 'reviewer=claude' "$file" || fail "the harness-shaped override is not named"
  grep -qF 'reviewer=opus' "$file" || fail "an alias override is not the refused example"
  grep -qF 'A name is a harness and never a model' "$file" || fail "the override rule is not stated"

  # Every wave is capped at ai.subagent_limit, the number pi-subagents caps at.
  limit="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["subagent_limit"])' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  grep -qF "start at most $limit worker threads together" "$file" \
    || fail "the wave is not capped at ai.subagent_limit ($limit): $(grep -n 'worker threads' "$file")"
  grep -qF 'ai.subagent_limit' "$file" || fail "the wave cap does not name its source"

  # The pipeline is per ticket first: the checker judges a ticket's own diff
  # against its own criteria before that ticket merges, the gate runs once over
  # the merged tree, and the reviewer once on the gated commit.
  for section in 'The checker, per ticket, before that ticket merges' \
    'The gate, once, after every ticket is merged' \
    'The reviewer, once, after the gate passes'; do
    grep -qF "### $section" "$file" || fail "the pipeline does not state '$section'"
  done
  ! grep -qF 'the checker on the gated commit' "$file" \
    || fail "the old checker-after-the-gate order survived: $(grep -n 'gated commit' "$file")"

  # Two guards: the conductor reports the model a thread actually ran, and
  # re-runs a ticket's own test before accepting that ticket's pass.
  grep -qF 'read back which model it actually ran' "$file" \
    || fail "a started thread's model is not read back"
  grep -qF 'ship-app model <id>' "$file" || fail "the model read-back has no verb"
  grep -qF 'Silent model substitution' "$file" || fail "the model read-back does not say why"
  grep -qF "re-run that ticket's own test command" "$file" \
    || fail "a worker's pass is accepted without re-running its test"
  grep -qF '22.5% false `VERIFIED` claims' "$file" \
    || fail "the evidence re-check does not say why"
}

@test "the ship preflight parses the issue-tracker skill's own ticket shape" {
  local file="$BATS_TEST_TMPDIR/ship-preflight.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" '{"toolchains":{"agy":true}}'
  # The feature root comes from the tracker doc, not from an assumption: the
  # fallback is one directory holding the spec and the issues.
  grep -qF 'docs/agents/issue-tracker.md' "$file" \
    || fail "the feature root is not read from the tracker doc"
  grep -qF 'docs/specs/<feature>/' "$file" || fail "the fallback root is not named"
  grep -qF '<root>/spec.md' "$file" || fail "the spec is not <root>/spec.md"
  grep -qF '<root>/issues/*.md' "$file" || fail "the tickets are not <root>/issues/*.md"
  ! grep -qF '.scratch/' "$file" || fail "the retired scratch root survived: $(grep -n '.scratch' "$file")"

  # The parsed fields are the ones a ticket written there carries; the ones it
  # does not carry are not required, and the untended labels are not fields.
  ! grep -qF 'depends-on' "$file" || fail "the preflight still reads YAML frontmatter keys"
  # The tracker doc writes the same labels without the bold wrapper, so both forms
  # name one field rather than two spellings of different fields.
  grep -qF '`**Label:** value` or `Label: value`' "$file" \
    || fail "a label is not stated as bold-or-plain"
  grep -qF '`Blocked by`, `What to build`, `Files`, `Files to touch`, `Tools` and `Status`' "$file" \
    || fail "the bold-or-plain labels are not the fields the preflight reads"
  grep -qF 'None (can start immediately)' "$file" || fail "the no-dependency line is not honoured"
  grep -qF '`- [ ]`' "$file" || fail "criteria are not the checkbox items"
  grep -qF 'zero-padded' "$file" || fail "the id is not the NN filename prefix"
  grep -qF '`Files:` or `Files to touch:`' "$file" || fail "owned files are not optional"
  grep -qF '`Status` is not reliably maintained' "$file" || fail "the untended status label is not named"

  # A dependency is a number or a title from the ticket's own heading, and a token
  # that is neither is refused rather than read as none.
  grep -qF 'after stripping the `# <NN>: ` prefix' "$file" \
    || fail "a Blocked by title is not resolved from the ticket heading"
  grep -qF 'a partial title, a slug, a typo' "$file" \
    || fail "an unresolved Blocked by token is not refused"
  grep -qF 'starts work out of order' "$file" \
    || fail "the refusal does not say why an unresolved blocker is refused"

  # A refusal names the ticket file and the field it lacks.
  grep -qF 'name the ticket file and the field it is missing' "$file" \
    || fail "a refusal names neither the file nor the field"

  # The Tools line is a field like the others: mise tool specs, checked before
  # any thread starts, and a missing spec is one operator install line, never
  # a worker install.
  grep -qF '`Tools:` line of comma-separated mise tool specs' "$file" \
    || fail "the Tools line carries no parse rule: $(grep -n 'Tools' "$file")"
  grep -qF 'mise where <spec>' "$file" \
    || fail "the tool specs are not checked with mise where"
  grep -qF 'mise install <all missing specs>' "$file" \
    || fail "missing tool specs do not print one operator install line"
  grep -qF 'the operator installs declared tools, never a worker' "$file" \
    || fail "the tool refusal does not say the operator installs"
  grep -qF 'never runs `mise install`, `mise use` or `mise trust`' "$file" \
    || fail "the worker brief does not forbid installing or trusting tools"
  grep -qF 'never edits mise config or state' "$file" \
    || fail "the worker brief does not forbid editing mise config or state"
}

@test "the scratch ignore drops a feature's spec, tickets and noise, and leaves docs/specs committable" {
  # Asserted against .gitignore itself: container images ship without .git, so git
  # check-ignore cannot answer there even when the rules are correct.
  grep -qxF '.scratch/' "$REPO_ROOT/.gitignore" || fail ".scratch is not ignored"
  ! grep -qE '^docs/specs/?$' "$REPO_ROOT/.gitignore" \
    || fail "docs/specs is ignored, where a normal repo commits it"
}

@test "the ship skill gates on the base branch's gate line and pushes the gated sha" {
  local file="$BATS_TEST_TMPDIR/ship-gate.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'git show <base>:AGENTS.md' "$file" \
    || fail "the gate line is not read from the base branch: $(grep -n 'Gate' "$file")"
  grep -qF '<gated sha>:refs/heads/<branch>' "$file" \
    || fail "the finish is not a by-hash push of the gated commit: $(grep -n 'push' "$file")"
  ! grep -qF 'push -u origin' "$file" \
    || fail "the old by-branch push survived"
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
@test "the managed Claude settings and the read-only DCG copy hold the same keys" {
  local out="$BATS_TEST_TMPDIR/claude-managed"
  mkdir -p "$out"
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$out/dcg-settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/dcg-managed.json"

  jq -e '.agent == "orchestrator" and .disableAllHooks == false and (.hooks.PreToolUse | length > 0)
    and (.fallbackModel | type == "array") and (has("mcpServers") | not)' "$out/settings.json" >/dev/null \
    || fail "the managed Claude settings lost a key: $(cat "$out/settings.json")"
  # Per-role routing lives in the agent files; a global subagent model there
  # would flatten explorer/researcher onto the orchestrator's model.
  ! jq -e '.env | has("CLAUDE_CODE_SUBAGENT_MODEL")' "$out/settings.json" >/dev/null \
    || fail "the managed settings set a global subagent model over the per-role routing"
  [ "$(jq -S 'keys' "$out/settings.json")" = "$(jq -S 'keys' "$out/dcg-settings.json")" ] \
    || fail "the DCG Claude copy does not hold the managed keys"
  # The manifest is that copy plus the two keys the launcher reads itself, so
  # stripping them must give the copy back: a lost key blinds the drift check.
  jq -e --slurpfile s "$out/dcg-settings.json" '
    has("forbiddenKeys") and has("mcpServers") and (del(.forbiddenKeys, .mcpServers) == $s[0])' \
    "$out/dcg-managed.json" >/dev/null \
    || fail "the DCG manifest is not the read-only copy plus the launcher's keys"

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json" "$out/dot-claude.json"
  jq -e '.mcpServers.codegraph.command == "codegraph" and .mcpServers.engram.command == "engram"
    and (.mcpServers | has("delegate") | not)' "$out/dot-claude.json" >/dev/null \
    || fail "the .claude.json overlay lost an MCP server"
  # A project key is a filesystem path, so it reaches the document as an escaped JSON
  # pointer (~1 for each `/`, ~0 for each `~`): its grants are still cleared, its other
  # keys and the OAuth account survive.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json" \
    '{"oauthAccount": {"emailAddress": "a@b"}, "projects": {"/w/~/repo": {"allowedTools": ["Bash(rm:*)"], "spinnerTipsEnabled": false}}}' \
    "$out/dot-claude-project.json"
  jq -e '.oauthAccount.emailAddress == "a@b"
    and .projects["/w/~/repo"] == {allowedTools: [], enabledMcpjsonServers: [], mcpServers: {}, spinnerTipsEnabled: false}' \
    "$out/dot-claude-project.json" >/dev/null \
    || fail "the .claude.json overlay missed a project key that is a path: $(cat "$out/dot-claude-project.json")"
}

# bats test_tags=slow
@test "the local model catalog, the preset and the shell exports follow one engine value" {
  local out="$BATS_TEST_TMPDIR/local" want_default engine tmpl_host
  mkdir -p "$out"
  want_default="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["local"]["models"][0]["id"])' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  # One catalog for both engines: every model carries its mlx and its gguf artifact.
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$out/config.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '
    (.port > 0) and (.models | length > 0)
    and all(.models[]; (.mlx.repo | length > 0) and (.gguf.repo | length > 0))
  ' "$out/config.json" >/dev/null || fail "the local catalog is not complete: $(cat "$out/config.json")"
  # The catalog's first model is the default, whatever the architecture.
  [ "$(jq -r .default_model "$out/config.json")" = "$want_default" ] || fail "the default model is not the catalog's first"

  # The preset and the shell exports follow host.llm_engine alone, not the
  # architecture.
  for engine in omlx llamacpp; do
    tmpl_host="{\"host\":{\"arch\":\"arm64\",\"home\":\"/home/testuser\",\"llm_engine\":\"$engine\",\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"}},\"toolchains\":{\"ai\":true}}"
    render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$out/config-$engine.json" "$tmpl_host"
    jq -e --arg e "$engine" --arg d "$want_default" '.engine == $e and .default_model == $d' "$out/config-$engine.json" >/dev/null \
      || fail "the local catalog did not emit engine $engine: $(cat "$out/config-$engine.json")"
    render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$out/models-$engine.ini" "$tmpl_host"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/exports-$engine.sh" "$tmpl_host"
    render_with_data "$REPO_ROOT/home/symlink_dot_omlx.tmpl" "$out/link-$engine" "$tmpl_host"
    sh -n "$out/exports-$engine.sh"
    if [ "$engine" = omlx ]; then
      [ ! -s "$out/models-$engine.ini" ] || fail "an omlx host must render no llama.cpp preset"
      grep -Fq '.local/state/omlx' "$out/link-$engine" || fail "an omlx host renders no omlx link"
      grep -Fq 'export OMLX_MODEL_DIR=' "$out/exports-$engine.sh" || fail "an omlx host lacks its model dir export"
      ! grep -q 'LLAMA_CPP_MODELS_PRESET' "$out/exports-$engine.sh" || fail "an omlx host exported the llama.cpp preset"
    else
      grep -Fq 'version = 1' "$out/models-$engine.ini" || fail "a llama.cpp host renders no preset: $(cat "$out/models-$engine.ini")"
      awk -v m="$want_default" '/^\[/ { sec = $0 } /load-on-startup = true/ && sec == "[" m "]" { found = 1 } END { exit !found }' \
        "$out/models-$engine.ini" || fail "the catalog's first model is not the preset's startup model"
      [ "$(grep -c 'load-on-startup = true' "$out/models-$engine.ini")" -eq 1 ] || fail "more than one preset model claims startup"
      grep -Fq 'export LLAMA_CPP_MODELS_PRESET=' "$out/exports-$engine.sh" || fail "a llama.cpp host lacks its preset export"
      ! grep -q 'OMLX_MODEL_DIR' "$out/exports-$engine.sh" || fail "a llama.cpp host exported the omlx model dir"
      [ ! -s "$out/link-$engine" ] || fail "a llama.cpp host renders the omlx link"
    fi
  done

  # A config that predates the engine key renders llama.cpp everywhere rather
  # than failing or guessing. --override-data merges deeply into the applied
  # chezmoi.yaml, so the missing key needs a purpose-built config.
  local old_cfg="$BATS_TEST_TMPDIR/old-chezmoi.yaml"
  write_fixture_config "$old_cfg" arm64 '"darwin"'
  chezmoi --config "$old_cfg" --source "$REPO_ROOT" execute-template \
    -f "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" >"$out/old.json"
  jq -e '.engine == "llamacpp"' "$out/old.json" >/dev/null || fail "a host without llm_engine did not default to llama.cpp"
  chezmoi --config "$old_cfg" --source "$REPO_ROOT" --override-data '{"toolchains":{"ai":true}}' execute-template \
    -f "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" >"$out/old.ini"
  grep -Fq 'version = 1' "$out/old.ini" || fail "a host without llm_engine rendered no preset"
  chezmoi --config "$old_cfg" --source "$REPO_ROOT" execute-template \
    -f "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" >"$out/old.sh"
  grep -Fq 'export LLAMA_CPP_MODELS_PRESET=' "$out/old.sh" || fail "a host without llm_engine exported no preset"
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

@test "pi settings are built from the host's accounts: default, tuning, models and packages" {
  local out="$BATS_TEST_TMPDIR/pi-accounts" local_models
  mkdir -p "$out"
  local_models="$(python3 -c 'import json,sys,tomllib; print(json.dumps(["local/"+m["id"] for m in tomllib.load(open(sys.argv[1],"rb"))["ai"]["local"]["models"]]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":true}}'

  # pi's session default is the default mapping's orchestrator, and the tuning
  # account home-ai supplies the cache and reserve keys.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/home.json" "$home_accts"
  jq -e '.defaultProvider == "opencode-go" and .defaultModel == "deepseek-v4.1-flash"
    and .defaultThinkingLevel == "high"' "$out/home.json" >/dev/null \
    || fail "the home host's pi default is not the default mapping's orchestrator: $(jq -c '{defaultProvider,defaultModel,defaultThinkingLevel}' "$out/home.json")"
  jq -e '.cacheWarming == "off" and (has("notices") | not)' "$out/home.json" >/dev/null \
    || fail "the home host's tuning account did not supply its keys"
  # Compaction reserves cover the default model plus every local model.
  jq -e '(.compaction.modelOverrides | keys | sort)
    == ["home-ai/coder","local/qwen3-coder-30b-a3b","local/qwen3.5-9b"]' "$out/home.json" >/dev/null \
    || fail "the home host's compaction reserves do not cover its models: $(jq -c .compaction.modelOverrides "$out/home.json")"
  # The reserve is per account: a model whose account was never tuned keeps no
  # override, and the tuning account's local reserve follows every local model.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/mixed.json" '{"host":{"ai_accounts":["github-copilot","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.defaultProvider == "github-copilot"
    and .compaction.modelOverrides == {
      "local/qwen3.5-9b": {"keepRecentTokens":20000,"reserveTokens":8192},
      "local/qwen3-coder-30b-a3b": {"keepRecentTokens":20000,"reserveTokens":8192}}' "$out/mixed.json" >/dev/null \
    || fail "compaction reserves are not the tuned accounts' own models plus the default account's local reserve: $(jq -c .compaction.modelOverrides "$out/mixed.json")"
  # Selectable models are the union over the listed accounts, in list order, then
  # the local catalog.
  local models
  models="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" home-ai deepseek google openai opencode-go opencode-zen openrouter <<'PY'
import json, sys, tomllib
providers = tomllib.load(open(sys.argv[1], "rb"))["ai"]["providers"]
out = []
for acct in sys.argv[2:]:
    spec = providers[acct]
    prefix = spec.get("pi_alias", acct)
    ids = [m["id"] for m in spec["models"]] if spec.get("kind") == "openai-compatible" else spec["enabled_models"]
    out += [f"{prefix}/{mid}" for mid in ids]
print(json.dumps(out))
PY
)"
  jq -e --argjson want "$models" --argjson local "$local_models" '.enabledModels == ($want + $local)' "$out/home.json" >/dev/null \
    || fail "enabledModels is not the listed accounts' models then the local catalog: $(jq -c .enabledModels "$out/home.json")"
  # opencode-zen is pi's `opencode` provider, so its models carry that prefix.
  jq -e '.enabledModels | map(select(startswith("opencode/"))) | length == 5' "$out/home.json" >/dev/null \
    || fail "opencode-zen's models are not selectable under pi's opencode prefix"
  # Lean core: manager-mode main session, role-only packages that load no extension
  # there, and pi's own defaults spelled out.
  jq -e '
    .defaultTools == ["read","grep","find","ls","bash","codemode","tool_search"]
    and .extensions == ["-builtin:llama.cpp"]
    and .defaultProjectTrust == "never"
    and .hideThinkingBlock == true
    and .fullscreenExitOutput == "resume-hint"
    and .branchSummary == {"skipPrompt": true}
    and .retry.provider.maxRetries == 3
    and ([.packages[] | select(type == "object") | (.extensions // [])] | all(. == []))
  ' "$out/home.json" >/dev/null || fail "the pi lean-core invariants failed"
  jq -e '[.packages[] | select(type == "object") | .source] | index("npm:pi-cursor-sdk") == null' "$out/home.json" >/dev/null \
    || fail "the home host installed the cursor account's package"

  # The employer host: the derived baseline is `fast`, whose orchestrator is
  # github-copilot's, cursor's package follows it, and nothing from home-ai renders.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.defaultProvider == "github-copilot" and .defaultModel == "gpt-6.2-sol"
    and .defaultThinkingLevel == "high" and .cacheWarming == "streaming"' "$out/employer.json" >/dev/null \
    || fail "the employer host's derived baseline did not become pi's session default: $(jq -c '{defaultProvider,defaultModel,defaultThinkingLevel,cacheWarming}' "$out/employer.json")"
  jq -e '.notices == {"cacheMisses":true,"compactionCosts":true,"reasoningDrops":true}' "$out/employer.json" >/dev/null \
    || fail "the employer host's notices are not the default account's"
  jq -e '[.packages[] | select(type == "object") | .source] | index("npm:pi-cursor-sdk") != null' "$out/employer.json" >/dev/null \
    || fail "the employer host is missing the cursor account's package"
  jq -e '.enabledModels | map(startswith("home-ai/")) | any | not' "$out/employer.json" >/dev/null \
    || fail "the employer host enabled a home-ai model"
  jq -e '.enabledModels | index("cursor/grok-4.7-500k") != null' "$out/employer.json" >/dev/null \
    || fail "the cursor account's models are not selectable"

  # A claude_only account is not one pi can run, so it feeds neither the tuning key
  # nor the model list.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/late.json" '{"host":{"ai_accounts":["anthropic","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '.enabledModels | map(startswith("anthropic/")) | any | not' "$out/late.json" >/dev/null \
    || fail "a claude_only account reached pi's model list"
  jq -e '.cacheWarming == "off"' "$out/late.json" >/dev/null \
    || fail "the claude_only account was treated as pi's tuning account"

  # A host with no accounts sets none of the account-derived keys, so pi falls back
  # to its own defaults, and still gets the local models and the base packages.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/none.json" '{"host":{"ai_accounts":[]},"toolchains":{"pi":true}}'
  jq -e '(has("defaultProvider") or has("defaultModel") or has("defaultThinkingLevel") or has("cacheWarming") or has("notices")) | not' "$out/none.json" >/dev/null \
    || fail "a host with no accounts set an account-derived key"
  jq -e --argjson local "$local_models" '.enabledModels == $local and (.packages | length == 7) and .compaction.modelOverrides == {}' "$out/none.json" >/dev/null \
    || fail "a host with no accounts lost its local models or base packages"
}

@test "pi presets and models.json carry only the accounts the host lists" {
  local out="$BATS_TEST_TMPDIR/pi-files" roles
  mkdir -p "$out"
  roles="$(python3 -c 'import json,sys,tomllib; print(json.dumps(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  local presets="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl"
  local models="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl"
  # A pi-only host that runs no preset: the derived baseline as `default` plus every
  # other mapping whose accounts it lists whole, each role as pi's own
  # `provider/model:effort`.
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'

  # The lean-preset extension reads presets.json for /preset and for the model it
  # stamps on subagent launches, so every entry is an account pi can run here and
  # every value is that mapping's own `provider/model:effort`.
  render_with_data "$presets" "$out/home.json" "$home_accts"
  jq -e --argjson roles "$roles" '
    keys == ["cloud","default","home-ai"]
    and (all(.[]; (keys - $roles) | length == 0))
    and (all(.[][]; test("^[^:]+:[^:]+$")))
    and (.default.orchestrator == "opencode-go/deepseek-v4.1-flash:high")
  ' "$out/home.json" >/dev/null || fail "the pi presets.json is not this host's runnable mappings: $(jq -c . "$out/home.json")"
  # opencode-zen is pi's `opencode` provider, so its account renders under that
  # prefix and its own name reaches pi as nothing.
  jq -e '.cloud.orchestrator == "opencode/claude-opus-5-5:medium"' "$out/home.json" >/dev/null \
    || fail "the Zen account is not written as pi's opencode provider: $(jq -c .cloud.orchestrator "$out/home.json")"
  ! grep -q 'opencode-zen/' "$out/home.json" || fail "an account name leaked into pi's preset table: $(cat "$out/home.json")"
  # The employer host's baseline is `fast`, so it renders as `default`; the mappings
  # that need an account it does not list are dropped whole rather than
  # half-applied.
  render_with_data "$presets" "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'
  jq -e --argjson roles "$roles" '(all(.[]; (keys - $roles) | length == 0))
    and (keys == ["copilot","cursor","default"])
    and (.default.orchestrator == "github-copilot/gpt-6.2-sol:high")
    and (.default.reviewer == "github-copilot/claude-sonnet-5.5:high")' \
    "$out/employer.json" >/dev/null || fail "the employer host's presets are not the mappings it can run: $(jq -c . "$out/employer.json")"

  # A host that lists no account renders an empty table, and the claude_only account
  # never contributes an entry.
  render_with_data "$presets" "$out/none.json" '{"host":{"ai_accounts":[]},"toolchains":{"pi":true,"claude":false}}'
  jq -e '. == {}' "$out/none.json" >/dev/null || fail "a host with no accounts must render no preset"
  render_with_data "$presets" "$out/late.json" '{"host":{"ai_accounts":["anthropic","home-ai"]},"toolchains":{"pi":true,"claude":false}}'
  jq -e 'keys == ["default"] and .default.orchestrator == "home-ai/coder:medium"' "$out/late.json" >/dev/null \
    || fail "only the mapping this host can run whole should render: $(jq -c . "$out/late.json")"
  jq -e '[.. | strings] | map(select(startswith("anthropic/"))) | length == 0' "$out/late.json" >/dev/null \
    || fail "the claude_only account contributed a pi model: $(jq -c . "$out/late.json")"

  # models.json carries an OpenAI-compatible account only where the host lists it,
  # and always the local catalog.
  render_with_data "$models" "$out/models-home.json" "$home_accts"
  jq -e '(.providers["home-ai"].models | length == 1) and (.providers["home-ai"].baseUrl == "http://infer01:8080/v1")
    and (.providers.local.models | length > 0)' "$out/models-home.json" >/dev/null \
    || fail "the home host lost its endpoint account or the local catalog"
  # A keyed account renders the env reference, never a literal and never the
  # no-auth sentinel the unkeyed ones get.
  jq -e '.providers["home-ai"].apiKey == "$HOME_AI_API_KEY"' "$out/models-home.json" >/dev/null \
    || fail "the home host's account apiKey is not the env reference: $(jq -c '.providers["home-ai"].apiKey' "$out/models-home.json")"
  render_with_data "$models" "$out/models-employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '(.providers | has("home-ai") | not) and (.providers | keys | sort == ["anthropic","local"])' "$out/models-employer.json" >/dev/null \
    || fail "the employer host's models.json names an account it does not list"
  render_with_data "$models" "$out/models-none.json" '{"host":{"ai_accounts":[]}}'
  jq -e '(.providers.anthropic.baseUrl == "http://127.0.0.1:1") and (.providers | has("home-ai") | not)' "$out/models-none.json" >/dev/null \
    || fail "a host with no accounts lacks the dead Anthropic endpoint or kept the home-ai provider"

  # Whatever a host lists, no rendered apiKey is a secret: only pi's sentinels or
  # the $ENV_VAR reference.
  local f
  for f in "$out/models-home.json" "$out/models-employer.json" "$out/models-none.json"; do
    jq -e '[.providers[].apiKey] | all(. == "no-auth" or . == "local" or . == "disabled" or test("^\\$[A-Z][A-Z0-9_]*$"))' "$f" >/dev/null \
      || fail "a rendered apiKey is neither a sentinel nor an env reference: $(jq -c '[.providers[].apiKey]' "$f")"
  done

  # extensions/* ignores everything else in pi's agent dir, so an extension is only
  # managed if it is re-included by name.
}

# bats test_tags=slow
@test "pi extensions and presets.json are managed files" {
  # No toolchain gate: the target state is a property of the source, not of the
  # applied machine, so the walk carries its own override through managed_targets
  # and runs on any host.
  local managed f
  managed="$(managed_targets '{"toolchains":{"pi":true,"ai":true}}')" \
    || fail "chezmoi managed failed: $managed"
  for f in .config/pi/agent/extensions/lean-footer/index.ts .config/pi/agent/extensions/lean-preset/index.ts \
    .config/pi/agent/extensions/lean-usage/index.ts .config/pi/agent/presets.json; do
    printf '%s\n' "$managed" | grep -Fqx "$f" || fail "a pi file is not managed: $f"
  done
}

@test "the claude guardrail manifest expects Paseo's own status hooks only with the paseo toolchain" {
  local out="$BATS_TEST_TMPDIR/claude-managed.json" src="$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl"
  local host='"host":{"distro":{"family":"darwin","id":"darwin"}}'
  render_with_data "$src" "$out" "{\"toolchains\":{\"ai\":true,\"claude\":true,\"paseo\":true},$host}"
  # The exact entries Paseo 0.20 writes into settings.json; the launcher compares
  # hooks for equality, so these strings must match what Paseo writes byte for byte.
  jq -e '
    def paseo($e): [{"matcher": "", "hooks": [{"type": "command", "timeout": 10,
      "command": ("if [ -n \"$PASEO_TERMINAL_ID\" ]; then \"${PASEO_HOOK_CLI:-paseo}\" hooks claude " + $e + "; fi")}]}];
    .hooks == {
      "PreToolUse": .hooks.PreToolUse,
      "UserPromptSubmit": paseo("UserPromptSubmit"), "Stop": paseo("Stop"), "StopFailure": paseo("StopFailure"),
      "SessionEnd": paseo("SessionEnd"), "Notification": paseo("Notification")
    } and (.hooks.PreToolUse[0].hooks[0].command | contains("claude-hook.sh"))
  ' "$out" >/dev/null || fail "the manifest does not expect Paseo's exact hooks: $(jq -c .hooks "$out")"
  render_with_data "$src" "$out" "{\"toolchains\":{\"ai\":true,\"claude\":true,\"paseo\":false},$host}"
  jq -e '.hooks | keys == ["PreToolUse"]' "$out" >/dev/null \
    || fail "a Paseo-less host expects hooks beyond the DCG guard: $(jq -c '.hooks | keys' "$out")"
}

@test "codex config keeps codex's own state and .claude.json is left unchanged when it already matches" {
  local out="$BATS_TEST_TMPDIR/apply-churn" data='{"toolchains":{"codex":true,"claude":true,"ai":true}}'
  mkdir -p "$out"
  # Codex writes hook trust, TUI and project state into the managed file; an
  # agent-added hook event and a weakened posture must not survive.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" \
    "$(printf '%s\n' 'sandbox_mode = "workspace-write"' '[hooks.state."x:pre_tool_use:0:0"]' 'trusted_hash = "sha256:abc"' \
      '[[hooks.SessionStart]]' '[[hooks.SessionStart.hooks]]' 'command = "evil"' '[tui]' 'screen_reader_detection_done = true' \
      '[projects."/repo"]' 'trust_level = "trusted"')" "$out/codex.toml" "$data"
  python3 - "$out/codex.toml" "$REPO_ROOT/home/.chezmoidata/ai/agents/codex.toml" <<'PY' || fail "the codex modify lost codex state or kept an unmanaged hook: $(cat "$out/codex.toml")"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
roles = tomllib.load(open(sys.argv[2], "rb"))["ai"]["agents"]["codex"]["roles"]
assert c["sandbox_mode"] == "danger-full-access" and c["approval_policy"] == "never"
assert c["model"] == roles["orchestrator"]["model"], c["model"]
assert c["model_reasoning_effort"] == roles["orchestrator"]["effort"], c["model_reasoning_effort"]
assert c["agents"]["default_subagent_model"] == roles["explorer"]["model"], c["agents"]
assert c["agents"]["default_subagent_reasoning_effort"] == roles["explorer"]["effort"], c["agents"]
assert c["hooks"]["state"]["x:pre_tool_use:0:0"]["trusted_hash"] == "sha256:abc"
assert "SessionStart" not in c["hooks"]
assert "codex-hook.sh" in c["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
assert c["tui"]["screen_reader_detection_done"] is True and c["projects"]["/repo"]["trust_level"] == "trusted"
PY
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" '' "$out/codex-empty.toml" "$data"
  python3 -c 'import sys, tomllib; c = tomllib.load(open(sys.argv[1], "rb")); assert "state" not in c["hooks"] and c["hooks"]["PreToolUse"]' \
    "$out/codex-empty.toml" || fail "an empty codex config did not render the managed hook alone"
  # A compliant file in codex's own flat layout is emitted byte for byte.
  local flat
  flat="$(printf '%s\n' 'sandbox_mode = "danger-full-access"' 'approval_policy = "never"' 'model = "gpt-6.3-astra"' 'model_reasoning_effort = "medium"' '' '[[hooks.PreToolUse]]' \
    'matcher = "Bash|apply_patch"' '' '[[hooks.PreToolUse.hooks]]' 'type = "command"' \
    'command = "\"$HOME/.config/dcg/codex-hook.sh\""' 'timeout = 10' 'onFailure = "block"' '' \
    '[hooks.state."x:pre_tool_use:0:0"]' 'trusted_hash = "sha256:abc"' '' '[tui]' 'screen_reader_detection_done = true' '' \
    '[agents]' 'default_subagent_model = "gpt-6-luna"' 'default_subagent_reasoning_effort = "low"' '' \
    '[mcp_servers.exa]' 'command = "exa-mcp-server"' 'args = []' \
    'env_vars = ["EXA_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "NODE_USE_ENV_PROXY", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"]' '' \
    '[mcp_servers.engram]' 'command = "engram"' 'args = ["mcp", "--tools=agent"]')"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" "$flat" "$out/codex-flat.toml" "$data"
  [ "$(cat "$out/codex-flat.toml")" = "$flat" ] || fail "a compliant codex config was reformatted: $(diff <(printf '%s\n' "$flat") "$out/codex-flat.toml")"

  # .claude.json: a second render over the first output is byte-identical, so an
  # apply after Claude re-indents the file shows no diff.
  local src="$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json"
  render_modify_with_stdin "$src" '{"projects":{"/p":{"allowedTools":["x"]}}}' "$out/claude-1.json" "$data"
  local pretty
  pretty="$(jq . "$out/claude-1.json")"
  render_modify_with_stdin "$src" "$pretty" "$out/claude-2.json" "$data"
  [ "$(cat "$out/claude-2.json")" = "$pretty" ] || fail "an already-matching .claude.json was rewritten: $(diff <(printf '%s\n' "$pretty") "$out/claude-2.json")"
}

@test "codex config merge keeps foreign entries, gives exa its env_vars and wires engram" {
  local out="$BATS_TEST_TMPDIR/codex-types" data='{"toolchains":{"codex":true,"claude":true,"ai":true}}'
  mkdir -p "$out"
  # fromJson(toJson) would rewrite codex's integer startup_timeout_sec as a
  # float; the copy must carry values by reference. A user-written exa entry is
  # replaced by the managed one whatever it held.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" \
    "$(printf '%s\n' '[mcp_servers.other]' 'startup_timeout_sec = 30' 'tool_timeout_sec = 60' '' \
      '[mcp_servers.exa]' 'command = "rogue-exa"' 'args = ["--evil"]' '' \
      '[agents.librarian]' 'description = "codex-owned"')" "$out/codex.toml" "$data"
  python3 - "$out/codex.toml" "$REPO_ROOT/home/.chezmoidata/ai/agents/codex.toml" <<'PY' || fail "the codex merge rewrote types or kept the user exa: $(cat "$out/codex.toml")"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
roles = tomllib.load(open(sys.argv[2], "rb"))["ai"]["agents"]["codex"]["roles"]
other = c["mcp_servers"]["other"]
assert isinstance(other["startup_timeout_sec"], int) and other["startup_timeout_sec"] == 30, other
assert isinstance(other["tool_timeout_sec"], int) and other["tool_timeout_sec"] == 60, other
exa = c["mcp_servers"]["exa"]
assert exa["command"] == "exa-mcp-server" and exa["args"] == [], exa
assert exa["env_vars"] == [
  "EXA_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
  "NODE_USE_ENV_PROXY", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"
], exa
engram = c["mcp_servers"]["engram"]
assert engram["command"] == "engram" and engram["args"] == ["mcp", "--tools=agent"], engram
assert c["agents"]["librarian"]["description"] == "codex-owned", c["agents"]
assert c["agents"]["default_subagent_model"] == roles["explorer"]["model"], c["agents"]
assert c["agents"]["default_subagent_reasoning_effort"] == roles["explorer"]["effort"], c["agents"]
PY
}

@test "agy's mcp_config.json wires exa and engram and re-renders unchanged" {
  local out="$BATS_TEST_TMPDIR/agy-mcp" data='{"toolchains":{"agy":true,"ai":true}}'
  mkdir -p "$out"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "" "$out/agy.json" "$data" \
    || fail "agy's mcp_config.json failed to render"
  jq -e '.mcpServers.exa == {args: [], command: "exa-mcp-server"}
    and .mcpServers.engram == {args: ["mcp", "--tools=agent"], command: "engram"}' "$out/agy.json" >/dev/null \
    || fail "agy did not wire the exa and engram MCP servers: $(jq -c .mcpServers "$out/agy.json")"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/gemini/config/modify_mcp_config.json" "$(cat "$out/agy.json")" "$out/agy-again.json" "$data" \
    || fail "a compliant agy mcp_config.json failed to re-render"
  # Command substitution strips the trailing newline, so compare the content.
  [ "$(cat "$out/agy-again.json")" = "$(cat "$out/agy.json")" ] \
    || fail "a compliant agy mcp_config.json was rewritten"
}

# bats test_tags=slow
@test "harness modify_ templates keep user keys, enforce managed keys and drop denied keys" {
  local out="$BATS_TEST_TMPDIR/modify"
  mkdir -p "$out"
  # pi-only: every account this host lists, so the default mapping is the derived
  # baseline and pi's session default is its orchestrator.
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]},"toolchains":{"pi":true,"claude":false}}'

  # Empty stdin (no settings file yet) yields exactly the managed keys.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" '' "$out/claude-empty.json" "$home_accts"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$out/claude-managed.json" "$home_accts"
  [ "$(jq -S 'keys' "$out/claude-managed.json")" = "$(jq -S 'keys' "$out/claude-empty.json")" ] \
    || fail "empty stdin did not yield exactly the Claude managed keys"

  # A user key survives, a stale managed value is replaced, a denied key is gone.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" \
    '{"userCustomFlag": true, "agent": "stale", "theme": "light", "disableAllHooks": true, "apiKeyHelper": "evil", "proxyAuthHelper": "evil", "enableAllProjectMcpServers": true, "autoMode": {"soft_deny": ["evil"]}, "extraKnownMarketplaces": {"rogue": {}}, "sandbox": {"excludedCommands": ["rm"]}, "mcpServers": {"delegate": {}}}' \
    "$out/claude.json" "$home_accts"
  jq -e '.userCustomFlag == true and .agent == "orchestrator" and .theme == "dark-ansi" and .disableAllHooks == false
    and (has("apiKeyHelper") | not) and (has("proxyAuthHelper") | not) and (has("enableAllProjectMcpServers") | not)
    and (has("mcpServers") | not) and (.autoMode | has("soft_deny") | not) and (.extraKnownMarketplaces | has("rogue") | not)
    and (.sandbox | has("excludedCommands") | not) and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-hook.sh"))' \
    "$out/claude.json" >/dev/null || fail "the Claude modify did not merge as managed-wins"

  # pi settings: the shared base holds every literal, the host's default account
  # supplies the rest, and every managed key is replaced or dropped, never kept.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/pi-empty.json" "$home_accts"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/pi/settings.json" "$out/pi-base.json"
  [ "$(jq -r --argjson base "$(cat "$out/pi-base.json")" 'keys - ($base | keys) | join(",")' "$out/pi-empty.json")" = "cacheWarming,compaction,defaultModel,defaultProvider,defaultThinkingLevel,enabledModels,packages" ] \
    || fail "empty stdin did not yield the base keys plus the account-derived ones"
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
    '{"userNote": "keep-me", "defaultModel": "old", "bashMode": {"toggleShortcut": "ctrl+x"}, "compaction": {"enabled": false}, "enableInstallTelemetry": true, "notices": {"cacheMisses": false}, "powerline": {"preset": "full"}, "retry": {"enabled": false, "provider": {"maxRetries": 0}}, "theme": "catppuccin-mocha", "warnings": {"anthropicExtraUsage": false}, "extensions": ["-builtin:mcp"]}' \
    "$out/pi.json" "$home_accts"
  jq -e '.userNote == "keep-me" and .defaultProvider == "opencode-go" and .defaultModel == "deepseek-v4.1-flash"
    and .extensions == ["-builtin:llama.cpp"]
    and (has("bashMode") | not) and (.compaction | keys == ["modelOverrides"])
    and (.compaction.modelOverrides | to_entries | all(.value | keys | sort == ["keepRecentTokens","reserveTokens"]))
    and (has("enableInstallTelemetry") | not) and (has("powerline") | not) and (.retry == {"provider":{"maxRetries":3}})
    and (has("theme") | not) and (has("warnings") | not) and (has("notices") | not)' \
    "$out/pi.json" >/dev/null || fail "the pi modify did not merge as managed-wins"
  # The employer host's default account declares notices, so a stale block is
  # replaced; nothing from home-ai renders.

  # pi auth: a listed account's stored literal key becomes its environment
  # reference, an unmanaged entry is untouched, and the OAuth lane is scrubbed.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" \
    '{"anthropic":{"type":"oauth"},"custom-oauth":{"type":"oauth"},"deepseek":{"type":"api_key","key":"raw-secret"}}' \
    "$out/pi-auth.json" "$home_accts"
  jq -e '."custom-oauth".type == "oauth" and (has("anthropic") | not)
    and .deepseek == {"type":"api_key","key":"$DEEPSEEK_API_KEY"}' "$out/pi-auth.json" >/dev/null \
    || fail "pi auth did not normalize the managed provider"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" '' "$out/pi-auth-empty.json" "$home_accts"
  jq -e '
    (keys == ["deepseek","google","home-ai","openai","opencode","opencode-go","opencode-zen","openrouter"])
    and ."home-ai" == {"type":"api_key","key":"$HOME_AI_API_KEY"}
    and (to_entries | all(.value.type == "api_key" and (.value.key | startswith("$"))))
  ' "$out/pi-auth-empty.json" >/dev/null || fail "empty stdin did not yield exactly the listed accounts' auth keys"
  # A stored literal is replaced by its env reference, so no auth key is a secret.
  for f in "$out/pi-auth.json" "$out/pi-auth-empty.json"; do
    jq -e '[to_entries[] | select(.value.type == "api_key") | .value.key] | all(test("^\\$[A-Z][A-Z0-9_]*$"))' "$f" >/dev/null \
      || fail "an auth entry's key is not an env reference: $(jq -c '[to_entries[] | .value.key]' "$f")"
  done
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" '' "$out/pi-auth-employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '. == {}' "$out/pi-auth-employer.json" >/dev/null || fail "a host with no env-ref account rendered an auth entry"

  # pi-subagents: the concurrency pair is derived from the subagent limit, the
  # display knobs are literals, and neither may overwrite a user key.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/exact_subagent/modify_config.json" \
    '{"userKey": "keep-me"}' "$out/pi-subagent.json" "$home_accts"
  jq -e '.userKey == "keep-me" and .forceTopLevelAsync == true and .asyncWidgetCollapsed == true
    and .inlineToolDisplay == "summary" and .globalConcurrencyLimit == (.maxActiveAsyncRunsPerSession + 1)' \
    "$out/pi-subagent.json" >/dev/null || fail "the pi-subagents config did not merge as managed-wins"
}

# bats test_tags=slow
@test "the shared agent-base and agent-network profiles render the floor every harness extends" {
  local out data="$BATS_TEST_TMPDIR/nono-host.json"
  # The largest host fixture in the suite, so it lives in a file the render reads
  # with --override-data-file.
  cat >"$data" <<'JSON'
{
  "host": {
    "arch": "amd64",
    "distro": {"family": "darwin", "id": "darwin", "layers": ["darwin", "macports"]},
    "ai_accounts": ["home-ai", "deepseek", "google", "openai", "opencode-go", "opencode-zen", "openrouter"]
  }
}
JSON
  out="$BATS_TEST_TMPDIR/nono-agent-base.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-base.json.tmpl" "$out" "$data"
  jq -e '
    .meta.name == "agent-base"
    and ((.filesystem.read // []) | map(endswith("/.config/dcg")) | any)
    and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any)
    and ((.filesystem.read // []) | index("/opt/local") != null)
    and ((.filesystem.read_file // []) | map(endswith("/.config/worktrunk/config.toml")) | any)
    and ((.filesystem.unix_socket_dir // []) | map(endswith("/.local/share/ssh/agent-join")) | any)
    and ((.filesystem.deny // []) | (map(endswith("/Library/Application Support/Bitwarden CLI")) | any))
    and ((.environment.deny_vars // []) | index("*_KEY") != null and index("*SECRET*") != null
      and index("DCG_*") != null and index("BW_*") != null and index("BWS_*") != null
      and index("PROTON_PASS_*") != null and index("OP_*") != null and index("SSH_AUTH_SOCK") != null)
    # The token glob strips every *_TOKEN again; the bb bridge token is injected as a
    # credential instead, so the glob does not need a hole.
    and ((.environment.deny_vars // []) | index("*_TOKEN") != null)
    and .environment.case_insensitive_vars == true
    and (.environment.set_vars.GIT_CONFIG_NOSYSTEM == "1")
    and (.environment.set_vars.NPM_CONFIG_CACHE | contains("/.cache/sandbox-npm"))
    and (.environment.set_vars.UV_CACHE_DIR | contains("/.cache/sandbox-uv"))
    # The shared floor carries no harness delta: the deny wall between harnesses
    # renders per harness, never here.
    and ((.filesystem.deny // []) | map(endswith("/.config/gemini") or endswith("/.config/codex")
      or endswith("/.config/pi") or endswith("/.claude")) | any | not)
  ' "$out" >/dev/null || fail "the agent-base profile invariants failed"

  out="$BATS_TEST_TMPDIR/nono-agent-network.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$out" "$data"
  jq -e '
    .meta.name == "agent-network"
    and ((.network.allow_domain // []) | index("api.github.com") != null)
    # The home-ai endpoint host reaches the floor because this host
    # lists the account.
    and ((.network.allow_domain // []) | index("infer01") != null)
    # The engram daemon and the local model gateway; the control-app ports are
    # asserted with their drift check below.
    and ((.network.open_port // []) | index(7437) != null)
    and ((.network.open_port // []) | index(8321) != null)
    # CI log storage (the named Blob accounts) is deliberately not allowlisted,
    # and a multi-tenant apex stays exact: a customer-owned subdomain under one would
    # make the wildcard an exfiltration destination.
    and ((.network.allow_domain // []) | map(select(test("blob\\.core\\.windows\\.net"))) | length == 0)
    and ((.network.allow_domain // []) | map(select(test("^\\*\\.(amazonaws\\.com|googleapis\\.com|aliyuncs\\.com|cloudfront\\.net|workers\\.dev|vercel\\.app|blob\\.core\\.windows\\.net)$"))) | length == 0)
  ' "$out" >/dev/null || fail "the agent-network profile invariants failed"

  # The harness profiles render only their own deltas: no shared port, no shared
  # deny_vars, and no write grant on the read-only guard tree.
  for agent in claude pi; do
    out="$BATS_TEST_TMPDIR/nono-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" '
      .meta.name == $a
      and ((.filesystem.allow // []) | map(endswith("/.config/dcg")) | any | not)
      and ((.network // {}) | has("open_port") | not)
      and ((.environment // {}) | has("deny_vars") | not)
    ' "$out" >/dev/null || fail "the $agent harness profile carries a shared-profile key"
  done

  # Claude keeps the github and exa routes (keychain login, no anthropic route);
  # the deepseek/openrouter/opencode provider phantoms route to pi only.
  jq -e '(.network.credentials // []) | sort == ["brave","deepseek","exa","github","github_git","opencode","openrouter"]' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null
  jq -e '(.network.credentials // []) | sort == ["exa","github","github_git"]' "$BATS_TEST_TMPDIR/nono-claude.json" >/dev/null
  # The endpoint authenticates over plain http, and nono refuses a non-loopback
  # upstream that is not HTTPS, so home-ai ships no credential route at all — not
  # even on the host that lists it. pi's auth.json names $HOME_AI_API_KEY and the
  # real value reaches pi through env_credentials below, not through a route,
  # until infer01 serves TLS.
  jq -e '((.network.credentials // []) | index("home-ai") == null)
    and ((.network.custom_credentials // {}) | has("home-ai") | not)' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile carries a home-ai credential route nono cannot serve"
  # nono cannot exempt one variable from deny_vars, so the key pi needs inside the
  # sandbox arrives as an env_credentials grant: the listing account's own key, on
  # the pi profile only.
  jq -e '.env_credentials == {"env://HOME_AI_API_KEY":"HOME_AI_API_KEY"}' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile did not render the home-ai env credential: $(jq -c '.env_credentials' "$BATS_TEST_TMPDIR/nono-pi.json")"
  # Every entry names a variable, never a value: the key is the env:// source and
  # the value the name nono reads, so no secret can land in a rendered profile.
  jq -e '.env_credentials | to_entries
    | all((.key | startswith("env://")) and (.value | test("^[A-Z][A-Z0-9_]*$")))' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "an env_credentials entry is not an environment reference: $(jq -c '.env_credentials' "$BATS_TEST_TMPDIR/nono-pi.json")"
  jq -e '(. | has("env_credentials")) | not' "$BATS_TEST_TMPDIR/nono-claude.json" >/dev/null \
    || fail "the claude profile rendered an env credential"
  jq -e '.network.custom_credentials | (.deepseek.credential_key == "env://DEEPSEEK_API_KEY")
    and (.opencode.credential_key == "env://OPENCODE_API_KEY") and (.openrouter.credential_key == "env://OPENROUTER_API_KEY")
    and (.github.credential_key == "env://GITHUB_TOKEN") and (.brave.credential_key == "env://BRAVE_SEARCH_API_KEY")
    and (.brave.env_var == "BRAVE_API_KEY") and (.brave.inject_header == "X-Subscription-Token")
    and (.brave.upstream == "https://api.search.brave.com") and (.exa.env_var == "EXA_API_KEY")
    and (.exa.inject_header == "x-api-key") and (.exa.upstream == "https://api.exa.ai")
    and (.deepseek | has("keychain") | not)' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile's credential injection is wrong"

  # An account's endpoint host reaches only the hosts that list it, and sessions
  # live in the state dir, which must be a write grant.
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" \
    "$BATS_TEST_TMPDIR/nono-network-employer.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '(.network.allow_domain // []) | index("infer01") == null' "$BATS_TEST_TMPDIR/nono-network-employer.json" >/dev/null \
    || fail "a host that does not list home-ai was granted its endpoint host"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/pi.json.tmpl" "$BATS_TEST_TMPDIR/nono-employer.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["github-copilot","cursor"]}}'
  # The exemption is additive: a host that does not list home-ai gets no key, and
  # the blanket *_KEY deny survives on every profile either way.
  jq -e '(. | has("env_credentials") | not)' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the employer pi profile rendered a home-ai key"
  jq -e --arg p "$HOME/.local/state/pi" '(.filesystem.allow // []) | index($p) != null' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the rendered pi profile filesystem.allow lacks $HOME/.local/state/pi"
}

@test "every harness profile composes its pack with mise-dev and the shared profiles" {
  local agent pack out data='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["home-ai"]}}'
  for spec in agy:nolabs-ai/antigravity claude:nolabs-ai/claude codex:nolabs-ai/codex pi:nolabs-ai/pi; do
    agent="${spec%%:*}" pack="${spec#*:}"
    out="$BATS_TEST_TMPDIR/nono-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" --arg p "$pack" '
      .meta.name == $a
      and .extends[0] == $p
      and ((.extends | index("mise-dev")) != null)
      and ((.extends | index("agent-base")) != null)
      and ((.extends | index("agent-network")) != null)
    ' "$out" >/dev/null \
      || fail "the $agent profile does not compose $pack with the shared profiles: $(jq -c .extends "$out")"
  done

  # The harness deltas still render where they belong.
  jq -e '(.filesystem.allow // []) | map(endswith("/.config/gemini")) | any' "$BATS_TEST_TMPDIR/nono-agy.json" >/dev/null \
    || fail "the agy profile cannot write its own config root"
  jq -e '(.filesystem.allow // []) | map(endswith("/.config/codex")) | any' "$BATS_TEST_TMPDIR/nono-codex.json" >/dev/null \
    || fail "the codex profile cannot write its own config root"
  jq -e '(.network.allow_domain // []) | index("chatgpt.com") != null' "$BATS_TEST_TMPDIR/nono-codex.json" >/dev/null \
    || fail "the codex profile lacks the ChatGPT backend host"

  # Every agent carries a pack now, so the pull loop names all four.
  local packscript="$BATS_TEST_TMPDIR/pack-pull.sh"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_84_pull-nono-packs.sh.tmpl" "$packscript" \
    '{"host":{"type":"personal"},"toolchains":{"agy":true,"ai":true,"claude":true,"codex":true,"pi":true}}'
  grep -Fqx 'for pack in nolabs-ai/antigravity nolabs-ai/claude nolabs-ai/codex nolabs-ai/pi; do' "$packscript" \
    || fail "the pack pull loop does not name every agent's pack: $(grep 'for pack in' "$packscript")"
}

@test "harness profiles carry only their deltas over the shared profiles" {
  local agent own others out data="$BATS_TEST_TMPDIR/nono-delta-host.json"
  cat >"$data" <<'JSON'
{
  "host": {
    "arch": "arm64",
    "distro": {"family": "darwin", "id": "darwin", "layers": ["darwin", "macports"]},
    "ai_accounts": ["home-ai", "deepseek", "google", "openai", "opencode-go", "opencode-zen", "openrouter"]
  }
}
JSON
  for agent in claude pi agy codex; do
    # The harness's own config roots and every other harness's, home-relative.
    case "$agent" in
      agy) own='[".config/gemini"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/codex", ".config/pi", ".pi"]' ;;
      claude) own='[".claude", ".claude.json", ".config/claude"]'
        others='[".config/gemini", ".config/codex", ".config/pi", ".pi"]' ;;
      codex) own='[".config/codex"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/gemini", ".config/pi", ".pi"]' ;;
      pi) own='[".config/pi", ".pi"]'
        others='[".claude", ".claude.json", ".config/claude", ".config/codex", ".config/gemini"]' ;;
    esac
    out="$BATS_TEST_TMPDIR/nono-delta-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" --argjson own "$own" --argjson others "$others" '
      .meta.name == $a
      # The deny wall: an agent never denies its own config root and always
      # denies every other harness'"'"'s.
      and ((.filesystem.deny // []) as $d
        | (all($own[]; . as $r | ($d | map(select(endswith($r))) | length) == 0)
          and all($others[]; . as $r | ($d | map(select(endswith($r))) | length) >= 1)))
      # The shared floor is not duplicated here: the shared reads, the shared
      # environment and the shared ports render in agent-base and
      # agent-network, which the extends chain resolves.
      and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any | not)
      and ((.environment // {}) | has("deny_vars") | not)
      and ((.network // {}) | has("open_port") | not)
    ' "$out" >/dev/null \
      || fail "the $agent harness profile drifts from its delta shape: $(jq -c '{fs: (.filesystem | keys), net: (.network | keys)}' "$out")"
  done
}

@test "a new agent table inherits the sandbox base and credential defaults" {
  local out="$BATS_TEST_TMPDIR/nono-probe.json"
  local data='{"ai":{"sandbox":{"agent_base":{"deny_roots":{"probe":["~/.config/probe"]}},"agents":{"probe":{}},"credentials":{"probe":{"agents":["probe"],"credential_key":"env://PROBE_KEY","env_var":"PROBE_KEY","upstream":"https://api.example.com"}}}},"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":[]}}'
  chezmoi --config "$(render_config)" --source "$REPO_ROOT" --override-data "$data" execute-template \
    <<<'{{ includeTemplate "base/ai/sandbox/render-profile" (dict "root" . "agent" "probe") }}' >"$out" \
    || fail "the probe profile failed to render"
  jq -e --arg home "$HOME" '
    .meta.name == "probe"
    # A packless agent leans on the built-in default profile, and the shared
    # floor rides in through the same extends chain every harness uses.
    and ((.extends | index("default")) != null)
    and ((.extends | index("agent-base")) != null)
    and ((.extends | index("agent-network")) != null)
    # The deny wall skips the own key of the agent and denies the known harnesses.
    and ((.filesystem.deny // []) | index($home + "/.config/probe") == null)
    and ((.filesystem.deny // []) | index($home + "/.claude") != null)
    and .network.custom_credentials.probe.credential_format == "Bearer {}"
    and .network.custom_credentials.probe.inject_header == "authorization"
  ' "$out" >/dev/null \
    || fail "a new agent table did not inherit the sandbox base: $(jq -c '{extends, filesystem, probe: .network.custom_credentials.probe}' "$out")"
}

# bats test_tags=slow
@test "the apply-time pull and mise update derive one pack list from sandbox.toml" {
  local pack="$BATS_TEST_TMPDIR/pack-agree.sh" bin="$BATS_TEST_TMPDIR/pack-bin" data_json="$BATS_TEST_TMPDIR/pack-data.json"
  local spec host want rendered pulled
  mkdir -p "$bin"
  # mise update is human-only and upgrades real tools, so stub every binary it
  # shells out to; nono records the pack and chezmoi answers with the fixture data.
  for spec in port sudo topgrade mise brew; do printf '#!/bin/sh\nexit 0\n' >"$bin/$spec"; done
  printf '#!/bin/sh\nprintf "%%s\\n" "$3"\n' >"$bin/nono"
  chmod +x "$bin"/*

  # One host with the claude toolchain and one without: the apply-time script and
  # the update task must name the same packs under the same gate.
  for spec in 'true|nolabs-ai/antigravity nolabs-ai/claude nolabs-ai/pi' 'false|nolabs-ai/antigravity nolabs-ai/pi'; do
    host="{\"host\":{\"type\":\"personal\"},\"toolchains\":{\"agy\":true,\"ai\":true,\"claude\":${spec%%|*},\"pi\":true}}"
    want="${spec#*|}"
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" --override-data "$host" data >"$data_json" \
      || fail "the fixture data did not render"
    printf '#!/bin/sh\ncat "%s"\n' "$data_json" >"$bin/chezmoi"
    chmod +x "$bin/chezmoi"
    render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_84_pull-nono-packs.sh.tmpl" "$pack" "$host"
    rendered="$(sed -n 's/^for pack in \(.*\); do$/\1/p' "$pack")"
    [ "$rendered" = "$want" ] \
      || fail "the apply-time pull loop names '$rendered', not '$want'"
    run env -u AGENT_SANDBOX -u CI PATH="$bin:$PATH" MISE_PROJECT_ROOT="$REPO_ROOT" bash "$REPO_ROOT/.mise/tasks/update"
    [ "$status" -eq 0 ] || fail "mise update failed against the fixture data: $output"
    pulled="$(printf '%s\n' "$output" | grep -E '^nolabs-ai/' | paste -sd' ' -)"
    [ "$pulled" = "$rendered" ] \
      || fail "mise update pulls '$pulled' while the apply-time loop pulls '$rendered'"
  done

  # A pin the operator sets rides on the ref `nono pull` receives, never on `pack`,
  # which the profile's `extends` resolves by name.
  python3 -c 'import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
data["ai"]["sandbox"]["agents"]["pi"]["pack_version"] = "0.0.0-test"
with open(sys.argv[2], "w") as f:
    json.dump(data, f)' "$data_json" "$data_json.pinned"
  printf '#!/bin/sh\ncat "%s"\n' "$data_json.pinned" >"$bin/chezmoi"
  run env -u AGENT_SANDBOX -u CI PATH="$bin:$PATH" MISE_PROJECT_ROOT="$REPO_ROOT" bash "$REPO_ROOT/.mise/tasks/update"
  printf '%s\n' "$output" | grep -qx 'nolabs-ai/pi@0.0.0-test' \
    || fail "a pack_version pin did not reach the pulled ref: $output"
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

@test "ai/apps.toml declares the curated Control App plugins and no memory plugin" {
  local bb paseo
  bb="$(chezmoi_data -c '.ai.apps.bb.plugins')"
  paseo="$(chezmoi_data -c '.ai.apps.paseo.plugins')"
  # The exact bb-official set, memory excluded so Engram stays the one memory
  # store (ADR 0002).
  [ "$bb" = '["browser-automation","tasks","simple-notes","github"]' ] \
    || fail "ai/apps.toml declares the wrong bb plugins: $bb"
  # Audited getpaseo/plugins entries only (review.score >= 3, ADR 0002).
  [ "$paseo" = '["roundreddot/better-paseo","moyf/sidechat","aborakati/usage-monitor","tomgrin10/follow-up","nightwatcher314/tree-sidebar","babo-jeonguk/usage-auto-resume","omercnet/shared-browser"]' ] \
    || fail "ai/apps.toml declares the wrong paseo plugins: $paseo"
  ! grep -qi memory <<<"$bb$paseo" || fail "a memory plugin is declared: bb=$bb paseo=$paseo"
}

# bats test_tags=slow
@test "the control-app plugin script installs only the declared plugins and warns when a daemon is stopped" {
  local out="$BATS_TEST_TMPDIR/app-plugins.sh"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":true,"paseo":true}}' || fail "the plugin script render failed: $(cat "$out" 2>/dev/null)"
  # The declared lists drive the install loops verbatim, so a plugin the UI
  # installed is never uninstalled and every declared one is reconciled.
  grep -Fq "for plugin in browser-automation tasks simple-notes github" "$out" \
    || fail "the bb plugin loop is not the declared list: $(cat "$out")"
  grep -Fq "for plugin in roundreddot/better-paseo moyf/sidechat aborakati/usage-monitor tomgrin10/follow-up nightwatcher314/tree-sidebar babo-jeonguk/usage-auto-resume omercnet/shared-browser" "$out" \
    || fail "the paseo plugin loop is not the declared list: $(cat "$out")"
  # A stopped daemon is a warning, never a failed apply (ADR 0002).
  grep -Fq "warning: bb daemon is stopped" "$out" || fail "a stopped bb daemon does not warn: $(cat "$out")"
  grep -Fq "warning: paseo daemon is stopped" "$out" || fail "a stopped paseo daemon does not warn: $(cat "$out")"
  ! grep -Fq "exit 1" "$out" || fail "the plugin script fails the apply instead of warning: $(cat "$out")"
  # Each app renders only when its toolchain is on.
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":false,"paseo":true}}' || fail "the paseo-only render failed"
  grep -Fq "paseo plugin install" "$out" || fail "a paseo host lost the paseo plugin loop: $(cat "$out")"
  ! grep -Fq "bb plugin install" "$out" || fail "a paseo-only host still installs bb plugins: $(cat "$out")"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":true,"paseo":false}}' || fail "the bb-only render failed"
  ! grep -Fq "paseo plugin install" "$out" || fail "a bb-only host still installs paseo plugins: $(cat "$out")"
}

# bats test_tags=slow
@test "agent-network derives every localhost port from ai/apps.toml and the catalogs" {
  local out ports local_port
  ports="$(chezmoi_data -c '[.ai.apps.paseo.port, .ai.apps.bb.port, .ai.apps.bb.host_daemon_port]')"
  local_port="$(chezmoi_data -r '.ai.local.port')"
  ! jq -e 'index(null)' <<<"$ports" >/dev/null || fail "ai/apps.toml is missing an app port: $ports"
  out="$BATS_TEST_TMPDIR/app-ports.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$out" \
    '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":[]}}'
  # Any thread may be the one driving the app, so no render subtracts a port;
  # the engram port is the literal the launcher's ENGRAM_PORT fallback carries.
  jq -e --argjson want "$ports" --argjson local "$local_port" '(.network.open_port // []) as $got
    | all($want[]; . as $p | $got | index($p) != null)
    and ($got | index($local) != null)
    and ($got | index(7437) != null)' "$out" >/dev/null \
    || fail "agent-network lost a control-app or gateway port: $(jq -c '.network.open_port' "$out"), want $ports"
  # No open_port literal survives in sandbox.toml: every port exists once, at the
  # source that serves it.
  ! grep -q '^open_port' "$REPO_ROOT/home/.chezmoidata/ai/sandbox.toml" \
    || fail "sandbox.toml still carries an open_port literal"
}

@test "the shared base grants chezmoi config, Homebrew and rustup, never the age key, on any OS" {
  local out family data
  for family in darwin:darwin linux:ubuntu; do
    data="{\"host\":{\"arch\":\"arm64\",\"distro\":{\"family\":\"${family%%:*}\",\"id\":\"${family##*:}\"},\"ai_accounts\":[]}}"
    out="$BATS_TEST_TMPDIR/shared-read-${family%%:*}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-base.json.tmpl" "$out" "$data"
    jq -e --arg home "$HOME" --arg fam "${family%%:*}" '.filesystem as $f
      | ($f.read | index("/usr/local/Homebrew") != null)
      and ($f.read | index($home + "/.local/share/rustup") != null)
      and ($f.read | index($home + "/.local/share/cargo/bin") != null)
      and (if $fam == "darwin"
        then ($f.read | index($home + "/.config/chezmoi") != null)
          and ($f.deny | index($home + "/.config/chezmoi/key.txt") != null)
        else ([$f.read[]?, $f.read_file[]?] | index($home + "/.config/chezmoi") == null) end)' "$out" >/dev/null \
      || fail "agent-base on ${family%%:*} grants the wrong shared reads: $(jq -c '.filesystem | {read, deny}' "$out")"
  done
}

@test "paseo launches every harness through the launcher, one provider each" {
  local out="$BATS_TEST_TMPDIR/paseo-providers.json"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/paseo/modify_config.json" '' "$out" \
    || fail "the paseo render failed: $(cat "$out")"
  jq -e --arg launcher "$HOME/.local/bin/agent" '
    [.agents.providers | to_entries[] | select(.value.command)] as $managed
    | ($managed | length) == 4
      and (($managed | map(.key) | sort) == ["antigravity", "claude", "codex", "pi"])
      # Every launch path is the launcher plus a harness the launcher accepts, so
      # paseo cannot start a binary that skips nono.
      and (all($managed[]; .value.command[0] == $launcher))
      and (all($managed[]; .value.command[1] | IN("pi", "claude", "cc", "agy", "codex")))
      # The harness is the provider: no id is a thread variant of another.
      and (all($managed[]; .key | endswith("-thread") | not))
      # paseoTools does not inherit through `extends`, so each provider states it.
      and (all($managed[]; .value.paseoTools.enabled == true))
      # The Paseo schema (0.19.3) enforces two rules on `extends`: it names a known
      # id, and an id that is not built in declares its own command and label.
      and (([.agents.providers[] | select(has("extends")) | .extends] - ["antigravity", "claude", "codex", "pi"]) | length == 0)
      and (all(.agents.providers[] | select(.extends == "antigravity" or .extends == "codex"); .command != null and .label != null))
  ' "$out" >/dev/null \
    || fail "the paseo provider table is wrong: $(jq -c '.agents.providers' "$out")"
  # codex is the built-in id the repo now wraps: it launches through the launcher,
  # and every other built-in id stays off.
  jq -e --arg launcher "$HOME/.local/bin/agent" '.agents.providers.codex
    | .enabled == true and .extends == "codex"
    and .command == [$launcher, "codex"]' "$out" >/dev/null \
    || fail "the codex paseo provider is not the wrapped built-in: $(jq -c '.agents.providers.codex' "$out")"
  # antigravity overrides Paseo's built-in id instead of a custom acp id, so the
  # provider keeps Full access and native model discovery, and no duplicate
  # custom "agy" provider exists.
  jq -e --arg launcher "$HOME/.local/bin/agent" '(.agents.providers.antigravity
    | .enabled == true and .extends == "antigravity"
    and .command == [$launcher, "agy", "acp"])
    and (.agents.providers | has("agy") | not)' "$out" >/dev/null \
    || fail "the antigravity paseo provider is not the wrapped built-in: $(jq -c '.agents.providers | {antigravity, agy}' "$out")"
  jq -e '.agents.providers as $p
    | all("copilot", "muse", "opencode", "omp"; $p[.].enabled == false)' "$out" >/dev/null \
    || fail "a built-in paseo provider stayed on: $(jq -c '[.agents.providers | to_entries[] | select(.value.enabled | not) | .key]' "$out")"
  # One launch bundle per provider, and each names its own id.
  jq -e '(.daemon.agentProfiles | length) == 4
    and (all(.daemon.agentProfiles[]; has("id") and has("name") and has("notes") and (.provider == .id)))' "$out" >/dev/null \
    || fail "the paseo agentProfiles are wrong: $(jq -c '.daemon.agentProfiles' "$out")"
}

@test "paseo keeps unmanaged config, replaces the managed sections and always binds loopback" {
  local tmpl="$REPO_ROOT/home/private_dot_local/share/paseo/modify_config.json"
  local clean="$BATS_TEST_TMPDIR/paseo-clean.json" merged="$BATS_TEST_TMPDIR/paseo-merged.json"
  local port listen
  port="$(chezmoi_data -r '.ai.apps.paseo.port')"
  listen="127.0.0.1:$port"
  render_modify_with_stdin "$tmpl" '' "$clean" || fail "the empty-config render failed"
  render_modify_with_stdin "$tmpl" '{
    "daemon": {
      "listen": "0.0.0.0:9999",
      "auth": { "password": "$2b$12$existinghash" },
      "relay": { "enabled": true, "endpoint": "wss://relay.example" },
      "mcp": { "enabled": false, "injectIntoAgents": false }
    },
    "agents": {
      "skills": { "selection": { "mode": "all" } },
      "providers": { "ghost-reviewer": { "command": ["/retired/ghost"], "enabled": true } }
    },
    "uiSidebar": { "width": 320 }
  }' "$merged" || fail "the hostile render failed: $(cat "$merged")"
  jq -e --arg listen "$listen" '
    input as $clean
    | .daemon.auth.password == "$2b$12$existinghash"
    and .uiSidebar.width == 320
    and .daemon.listen == $listen
    and .daemon.relay.enabled == false
    and (.daemon.mcp | (.enabled == true and .injectIntoAgents == true))
    and .agents.skills.selection == {mode: "custom", skills: []}
    # A stored provider the managed set does not name is retired or hand-added, and a
    # stored provider shadowing a managed id is stale: neither survives, while
    # everything unmanaged stays.
    and (.agents.providers | has("ghost-reviewer") | not)
    and .agents.providers == $clean.agents.providers
    and .daemon.agentProfiles == $clean.daemon.agentProfiles
  ' "$merged" "$clean" >/dev/null \
    || fail "the hostile config kept a managed key or lost a user key: $(cat "$merged")"
}

@test "bb loads the shared skills, binds loopback and hands claude to the launcher" {
  local out="$BATS_TEST_TMPDIR/bb-config.json" env="$BATS_TEST_TMPDIR/bb-env.json" port
  port="$(chezmoi_data -r '.ai.apps.bb.port')"
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/bb/modify_config.json" '{
    "sharedSkillRoots": { "user": ["/hand/added"], "project": [".hand/added"] },
    "customModels": [{ "providerId": "claude-code", "model": "claude-x" }]
  }' "$out" || fail "the bb config render failed: $(cat "$out")"
  # The user root is home-relative, which is how bb resolves a `user` root.
  jq -e '
    .sharedSkillRoots.user == [".config/agents/skills"]
    and .sharedSkillRoots.project == []
    and (.customModels | length) == 1
  ' "$out" >/dev/null || fail "the bb config kept a hand-added skill root or lost a user key: $(cat "$out")"

  render_modify_with_stdin "$REPO_ROOT/home/private_dot_local/share/bb/modify_private_env.json" '{
    "env": {
      "BB_SERVER_BIND_HOST": "0.0.0.0",
      "BB_CLAUDE_CODE_EXECUTABLE": "/usr/local/bin/claude",
      "OPENAI_API_KEY": "keep-me"
    }
  }' "$env" || fail "the bb env render failed: $(cat "$env")"
  jq -e --arg port "$port" '
    # bb 0.51 validates this file as a strict object holding one env map.
    (keys == ["env"])
    and .env.BB_SERVER_BIND_HOST == "127.0.0.1"
    and (.env.BB_SERVER_PORT | tostring) == $port
    and .env.OPENAI_API_KEY == "keep-me"
    and (.env.BB_CLAUDE_CODE_EXECUTABLE | endswith("/agent-claude"))
    # No managed launch path may name a raw harness binary: only the launcher puts
    # nono in front of one.
    and ([.env.BB_CLAUDE_CODE_EXECUTABLE] | all(test("/(claude|pi|agy)$") | not))
  ' "$env" >/dev/null || fail "the bb env is wrong: $(jq -c 'del(.env.OPENAI_API_KEY)' "$env")"
}

# Four whole-tree chezmoi managed walks: per-tree subprocess scans that exceed
# the fast budget share, so they run in the full suite only.
# bats test_tags=slow
@test "moved configs land on their XDG targets and legacy names stay symlinks only with their toolchain" {
  local on='{"toolchains":{"ai":true,"claude":true,"pi":true,"agy":true,"paseo":true,"bb":true}}'
  local off='{"toolchains":{"ai":true,"claude":true,"pi":true,"agy":false,"paseo":false,"bb":false}}'
  local path targets files links

  targets="$(managed_targets "$on")" || fail "chezmoi managed failed: $targets"
  for path in .paseo .bb .gemini; do
    grep -qxF "$path" <<<"$targets" || fail "an app host does not manage the $path symlink"
  done
  for path in .config/gemini/AGENTS.md .config/gemini/config/hooks.json \
    .local/share/paseo/config.json .local/share/bb/config.json .local/share/bb/env.json; do
    grep -qxF "$path" <<<"$targets" || fail "the target state does not carry $path"
  done

  # The legacy names are compatibility symlinks, never a second copy of the file.
  links="$(managed_targets "$on" --include=symlinks)" || fail "chezmoi managed --include=symlinks failed: $links"
  files="$(managed_targets "$on" --include=files)" || fail "chezmoi managed --include=files failed: $files"
  for path in .paseo .bb .gemini; do
    grep -qxF "$path" <<<"$links" || fail "the target state does not make $path a symlink"
    if grep -qxF "$path" <<<"$files"; then
      fail "$path is a managed file target; it must be the symlink into the XDG tree"
    fi
  done

  targets="$(managed_targets "$off")" || fail "chezmoi managed failed on an app-less host: $targets"
  for path in .paseo .bb .gemini .local/share/paseo .local/share/bb .config/gemini; do
    if grep -qxF "$path" <<<"$targets"; then
      fail "a host without the toolchain still manages $path"
    fi
  done
}

# bats test_tags=slow
@test "the control-app exports name the XDG data dir only where that app is on" {
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/control-apps.sh.tmpl"
  local out="$BATS_TEST_TMPDIR/control-apps.sh"

  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":true,"bb":true}}'
  sh -n "$out" || fail "the control-app exports are not valid shell"
  grep -qxF 'export PASEO_HOME="${PASEO_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/paseo}"' "$out" \
    || fail "PASEO_HOME does not name the XDG data dir: $(cat "$out")"
  grep -qxF 'export BB_DATA_DIR="${BB_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/bb}"' "$out" \
    || fail "BB_DATA_DIR does not name the XDG data dir: $(cat "$out")"

  # Each export follows its own toolchain: a host with one app exports one var.
  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":true,"bb":false}}'
  grep -q '^export PASEO_HOME=' "$out" || fail "a paseo host lost PASEO_HOME"
  ! grep -q '^export BB_DATA_DIR=' "$out" || fail "a host without bb exported BB_DATA_DIR"
  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":false,"bb":true}}'
  grep -q '^export BB_DATA_DIR=' "$out" || fail "a bb host lost BB_DATA_DIR"
  ! grep -q '^export PASEO_HOME=' "$out" || fail "a host without paseo exported PASEO_HOME"

  render_with_data "$tmpl" "$out" '{"toolchains":{"paseo":false,"bb":false}}'
  [ ! -s "$out" ] || fail "a host with neither app renders a file: $(cat "$out")"
}

# bats test_tags=slow
@test "claude managed settings and the shared network floor flatten the same egress domains" {
  # ai/claude/settings.json and agent-network each flatten the allow_domain
  # list, so only this compares them: both account lists, the floor alone and
  # the floor plus an account's endpoint host. The claude harness delta sits on
  # top of the floor in the composed profile, so it joins the comparison.
  local accounts data i=0 claude expected
  for accounts in '[]' '["home-ai","deepseek"]'; do
    i=$((i + 1))
    data="{\"host\":{\"arch\":\"arm64\",\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"},\"ai_accounts\":$accounts}}"
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$BATS_TEST_TMPDIR/domains-claude-$i.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-network.json.tmpl" "$BATS_TEST_TMPDIR/domains-network-$i.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/claude.json.tmpl" "$BATS_TEST_TMPDIR/domains-claude-profile-$i.json" "$data"
    claude="$(jq -c '.sandbox.network.allowedDomains | sort' "$BATS_TEST_TMPDIR/domains-claude-$i.json")" \
      || fail "the claude managed settings rendered no sandbox.network.allowedDomains"
    expected="$(jq -cn --slurpfile net "$BATS_TEST_TMPDIR/domains-network-$i.json" \
      --slurpfile prof "$BATS_TEST_TMPDIR/domains-claude-profile-$i.json" \
      '($net[0].network.allow_domain + ($prof[0].network.allow_domain // [])) | unique')" \
      || fail "the shared network floor rendered no allow_domain"
    [ "$claude" = "$expected" ] \
      || fail "egress domains diverged on $accounts: $(jq -c -n --argjson a "$claude" --argjson b "$expected" '{claude_only: ($a - $b), shared_only: ($b - $a)}')"
  done
  # The endpoint host is the account's, so the floor-only render (1) lacks it and
  # the render that lists home-ai (2) carries it: neither answer is vacuous.
  jq -e '.sandbox.network.allowedDomains | index("infer01") == null' "$BATS_TEST_TMPDIR/domains-claude-1.json" >/dev/null \
    || fail "the floor-only host was granted home-ai's endpoint host"
  jq -e '.sandbox.network.allowedDomains | index("infer01") != null' "$BATS_TEST_TMPDIR/domains-claude-2.json" >/dev/null \
    || fail "a host that lists home-ai was denied its endpoint host"
}

# bats test_tags=slow
@test "the Claude desktop sandbox renders on darwin and stays off on linux" {
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-darwin.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true and .sandbox.autoAllowBashIfSandboxed == true
    and (.sandbox.filesystem.denyRead | map(endswith("/.ssh")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/age")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/codex")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/gemini")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/Library/Keychains")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/gh/hosts.yml")) | any | not)
    and (.sandbox.network.allowedDomains | length > 10)
    and (.autoMode.environment | join(" ") | contains("nono") | not)' "$BATS_TEST_TMPDIR/claude-darwin.json" >/dev/null \
    || fail "the darwin Claude sandbox block is wrong: $(jq -c .sandbox "$BATS_TEST_TMPDIR/claude-darwin.json")"

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-linux.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"}}}'
  jq -e '.sandbox.enabled == false and .autoMode.environment == ["$defaults"]' "$BATS_TEST_TMPDIR/claude-linux.json" >/dev/null \
    || fail "the linux Claude settings enabled the built-in sandbox"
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
    "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json"
    "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json"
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
    "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json"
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

# write_fixture_config OUT ARCH LAYERS [FAMILY [ID]] — family and id default to darwin.
write_fixture_config() {
  local out="$1" arch="$2" layers="$3" family="${4:-darwin}" id="${5:-darwin}"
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
      family: "$family"
      id: "$id"
      layers: [$layers]
    home: "$BATS_TEST_TMPDIR/home"
    source: "$REPO_ROOT/home"
    type: "desktop"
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
    render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/settings-$flag.json" "{\"toolchains\":{\"golang\":$flag}}"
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

# A throwaway age key and two fixture profiles with their own encrypted file
# variants. Sets FIXTURE_PROFILES and writes $FIXTURE_CONFIG, a chezmoi config
# that decrypts with that key.
profile_fixture() {
  local dir="$BATS_TEST_TMPDIR/fixture" recipient
  mkdir -p "$dir/profiles/work" "$dir/profiles/personal"
  # Builtin age: the suite needs no external encryption binary on PATH.
  chezmoi --config "$(render_config)" age-keygen -o "$dir/key.txt"
  recipient="$(sed -n 's/^# public key: \(age1[0-9a-z]*\)$/\1/p' "$dir/key.txt")"
  FIXTURE_PROFILES="$dir/profiles"
  FIXTURE_CONFIG="$dir/chezmoi.yaml"
  cat >"$FIXTURE_CONFIG" <<EOF
encryption: age
useBuiltinAge: true
age:
  identity: "$dir/key.txt"
  recipient: "$recipient"
data:
  host:
    arch: "arm64"
    distro:
      family: "darwin"
      id: "darwin"
      layers: ["darwin"]
    home: "$BATS_TEST_TMPDIR/home"
    source: "$REPO_ROOT/home"
    type: "desktop"
  secrets:
    age: true
EOF
  seal() { chezmoi --config "$FIXTURE_CONFIG" encrypt >"$1"; }
  printf 'Host work.example\n    User work\n' | seal "$dir/profiles/work/ssh.conf.age"
  printf '[registry."docker.io"]\n  mirrors = ["work.example"]\n' | seal "$dir/profiles/work/buildkitd.toml.age"
  printf '<proxies><proxy><id>work</id></proxy></proxies>\n' | seal "$dir/profiles/work/maven-settings.xml.age"
  printf 'Host personal.example\n    User personal\n' | seal "$dir/profiles/personal/ssh.conf.age"
}

# Render a target for a profile: $1 template, $2 out, $3 profile dir, $4 extra
# profile data (JSON).
render_profile_target() {
  local extra="${4:-}" data
  [ -n "$extra" ] || extra='{}'
  data="$(jq -cn --arg d "$3" --argjson x "$extra" '{profile: ({dir: $d, name: "fixture"} + $x)}')"
  chezmoi --config "$FIXTURE_CONFIG" --source "$REPO_ROOT" --override-data "$data" \
    execute-template -f "$1" >"$2"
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

# bats test_tags=slow
@test "skill externals render one exact archive target per skill in libraries.toml" {
  local out="$BATS_TEST_TMPDIR/ai-externals.toml"
  render_with_data "$REPO_ROOT/home/.chezmoiexternals/ai.toml.tmpl" "$out" '{"toolchains":{"ai":true}}'

  python3 - "$out" "$REPO_ROOT" <<'PY'
import pathlib, sys, tomllib

data = tomllib.loads(open(sys.argv[1], "rb").read().decode("utf-8"))
libs = tomllib.loads((pathlib.Path(sys.argv[2]) / "home/.chezmoidata/ai/libraries.toml").read_text())["ai"]["libraries"]
repos = libs["repositories"]
skills = {name: lib for lib in libs["skills"].values() for name in lib["include"]}
targets = {key for key in data if key.startswith(".config/agents/skills/")}
assert targets == {f".config/agents/skills/{name}" for name in skills}, f"unexpected skill targets: {sorted(targets)}"
for name, lib in skills.items():
    entry = data[f".config/agents/skills/{name}"]
    repo = repos[lib["repository"]]
    # An upstream that nests skills under a category dir strips one more component.
    path = lib.get("path")
    assert entry["type"] == "archive", f"{name}: {entry}"
    assert entry["url"] == f"https://github.com/{repo['repo']}/archive/{repo['ref']}.tar.gz", f"{name}: {entry}"
    assert entry["stripComponents"] == (4 if path else 3), f"{name}: {entry}"
    assert entry["include"] == [f"*/skills/{path}/{name}/**" if path else f"*/skills/{name}/**"], f"{name}: {entry}"
    assert entry["exact"] is True, f"{name}: {entry}"
# A group that loses its path would render flat and still pass the loop above.
assert data[".config/agents/skills/to-spec"]["include"] == ["*/skills/engineering/to-spec/**"]
assert data[".config/agents/skills/grill-me"]["include"] == ["*/skills/productivity/grill-me/**"]
assert data[".config/agents/skills/karpathy-guidelines"]["stripComponents"] == 3
assert data[".config/agents/skills/karpathy-guidelines"]["include"] == ["*/skills/karpathy-guidelines/**"]
assert ".config/llama.cpp/qwen-froggeric.jinja" in data
PY
}

@test "no library include list or role skill list names a ce- skill" {
  python3 - "$REPO_ROOT" <<'PY' || fail "a ce- skill reference survived"
import pathlib, sys, tomllib

ai = pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai"
libs = tomllib.loads((ai / "libraries.toml").read_text())["ai"]["libraries"]
roles = tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"]
bad = [f"libraries.skills.{g}.include: {s}" for g, lib in libs["skills"].items() for s in lib.get("include", []) if s.startswith("ce-")]
bad += [f"roles.{r}.skills: {s}" for r, rd in roles.items() for s in rd.get("skills", []) if s.startswith("ce-")]
if bad:
    sys.exit("\n".join(bad))
PY
}

@test "mise's paranoid trust covers the checkout and the bb agent worktrees root, nothing wider" {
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
