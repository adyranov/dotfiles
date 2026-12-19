# Shared render helpers for the render-* suites: sourced via load, never run as a suite.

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

# A chezmoi call is the word at the start of a command slot, so this matches
# `chezmoi init` and `run chezmoi data` but not a fixture's $bin/chezmoi stub,
# `command -v chezmoi`, or a message that names the tool. A call nested in
# `$(...)`, backticks, or a `bash -c`/`sh -c` payload counts too; the `$(` and
# backtick openers only match where a command can start, so a fixture string
# such as `czs=cd $(chezmoi source-path)` stays data. The slots are character
# classes rather than \b: BSD grep does not compile \b in an ERE, and a pattern it
# cannot compile matches nothing, which would let this guard pass forever.
chezmoi_calls() {
  # The pattern is a regex: its $ anchors must not expand (SC2016).
  # shellcheck disable=SC2016
  grep -nE '((bash|sh|zsh|dash)[[:space:]]+-c[[:space:]]+.*chezmoi([[:space:]]|$))|(^[[:space:]]*(([|;&(]|[[:alnum:]_]+=[^[:space:]]*)[[:space:]]*)*(\$\( ?|`)?(chezmoi|run[[:space:]]+chezmoi)([[:space:]]|$))|(^|[[:space:]])(\(|`)(chezmoi|run[[:space:]]+chezmoi)([[:space:]]|$)' "$@" |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'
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

# One field of a rendered ship role-table row: $1 file, $2 role, $3 column (1
# role, 2 harness, 3 model, 4 effort), backticks stripped.
ship_row() {
  awk -F'|' -v role="$2" -v n="$3" '
    $2 == " `" role "` " { f = $(n + 1); gsub(/^[ \t]+|[ \t]+$/, "", f); gsub(/`/, "", f); print f }' "$1"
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

# A throwaway age key and two fixture profiles with their own encrypted file
# variants. Sets FIXTURE_PROFILES and writes $FIXTURE_CONFIG, a chezmoi config
# that decrypts with that key.
profile_fixture() {
  local dir="$BATS_TEST_TMPDIR/fixture" recipient
  mkdir -p "$dir/profiles/work" "$dir/profiles/personal"
  # Builtin age: the suite needs no external encryption binary on PATH.
  chezmoi --config "$(render_config)" age-keygen -o "$dir/key.txt"
  recipient="$(sed -n 's/^# public key: \(age1[0-9a-z]*\)$/\1/p' "$dir/key.txt")"
  # The loaded suites read FIXTURE_PROFILES; shellcheck sees one file (SC2034).
  # shellcheck disable=SC2034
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
