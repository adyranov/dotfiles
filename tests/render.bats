#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'

# Render the config template non-interactively and drop the tip banners, so the
# output is the YAML chezmoi would write. $1 is the source root (default: repo's).
config_render() {
  local src="${1:-$REPO_ROOT/home}"
  chezmoi --source "$src" execute-template --init -f "$src/.chezmoi.yaml.tmpl" </dev/null \
    | sed -n '/^cacheDir:/,$p'
}

# The host key helper, given the machine id in DOTFILES_MACHINE_ID.
host_key() {
  chezmoi --source "$REPO_ROOT" execute-template --init \
    '{{ includeTemplate "base/helpers/host-id" (dict "root" .) }}'
}

# A scratch source tree for config renders: the config template, its template
# directory, and the static data the template reads directly. Prints its path;
# the caller writes .chezmoidata/hosts.toml.
config_src() {
  local src="$BATS_TEST_TMPDIR/src"
  mkdir -p "$src/.chezmoidata"
  cp "$REPO_ROOT/home/.chezmoi.yaml.tmpl" "$src/"
  ln -sfn "$REPO_ROOT/home/.chezmoitemplates" "$src/.chezmoitemplates"
  ln -sfn "$REPO_ROOT/home/.chezmoidata/ai" "$src/.chezmoidata/ai"
  printf '%s\n' "$src"
}

# A scratch source tree whose hosts.toml registers $DOTFILES_MACHINE_ID's key with
# [$defaults] toolchains and the extra [hosts.<key>] lines the caller passes.
# Prints the source root.
registered_src() {
  local src key
  src="$(config_src)"
  key="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  {
    printf '[defaults]\ntoolchains = [%s]\n\n[hosts.%s]\nlabel = "fixture-laptop"\n' "${1:-}" "$key"
    printf '%s\n' "${2:-}"
  } >"$src/.chezmoidata/hosts.toml"
  printf '%s\n' "$src"
}

@test "all .chezmoidata TOML files parse cleanly with no template directives" {
  local f
  while IFS= read -r f; do
    ! grep -Fq '{{' "$f" || fail "template directive found in static data: $f"
    python3 -c 'import tomllib, sys; tomllib.load(open(sys.argv[1], "rb"))' "$f" || fail "invalid TOML: $f"
  done < <(find "$REPO_ROOT/home/.chezmoidata" -name '*.toml' | sort)
}

@test "chezmoi config template renders cleanly non-interactively" {
  run chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null
  [ "$status" -eq 0 ] || fail "config template failed: $output"
  printf '%s\n' "$output" | sed -n '/^hooks:/,$p' | yq -e '.data.host.distro.id and .data.toolchains' >/dev/null \
    || fail "the rendered chezmoi.yaml failed YAML validation"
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

@test "a registered host renders its entry with no prompt" {
  local src rendered
  src="$(config_src)"
  cat >"$src/.chezmoidata/hosts.toml" <<EOF
[owner]
name = "Fixture Owner"
email = "fixture@example.com"
gpg_sign = "0xFIXTURESIGN"
gpg_encrypt = "0xFIXTUREENCRYPT"

[defaults]
toolchains = ["ai", "golang", "rust"]

[distros.macports]
scripts = "darwin"
layers = ["darwin", "macports"]

[hosts.$(DOTFILES_MACHINE_ID="fixture-machine" host_key)]
label = "fixture-laptop"
ai_accounts = ["home-ai", "github-copilot"]
personal_apps = true
employer_settings = true
distro = "macports"
toolchains = ["ai", "golang"]
corporate_ca = true
llm_model = "fixture-model"
EOF
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" || fail "the registered host render failed"
  # interactive true with no terminal: the entry, not a prompt, set it.
  printf '%s\n' "$rendered" | yq -e '
    (.data.host.ai_accounts | join(",")) == "home-ai,github-copilot"
    and .data.host.personal_apps == true
    and .data.host.employer_settings == true
    and .data.host.interactive == true
    and .data.host.corporate_ca == true
    and .data.host.llm_model == "fixture-model"
    and .data.host.distro.id == "darwin"
    and (.data.host.distro.layers | join(",")) == "darwin,macports"
    and .data.secrets.age == true
    and .data.personal.name == "Fixture Owner"
    and .data.gpg.sign == "0xFIXTURESIGN"
    and .data.gpg.encrypt == "0xFIXTUREENCRYPT"
    and .data.toolchains.ai and .data.toolchains.golang
    and .data.toolchains.node and .data.toolchains.python
    and .data.toolchains.rust == false
    and (.data.toolchains.claude // false) == false
  ' >/dev/null || fail "the registered host did not take its entry: $rendered"
}

@test "a host entry's omitted fields render neutral, and restricted and an explicit toolchain list are honoured" {
  local src rendered
  # Omitted: no accounts, no app switches, no CA, not restricted, and the
  # [defaults] toolchains (ai pulls node and python) rather than nothing.
  src="$(registered_src '"ai", "kubernetes"')"
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" || fail "the registered host render failed"
  printf '%s\n' "$rendered" | yq -e '
    (.data.host.ai_accounts | length) == 0
    and .data.host.personal_apps == false
    and .data.host.employer_settings == false
    and .data.host.corporate_ca == false
    and .data.host.restricted == false
    and ([.data.toolchains | to_entries[] | select(.value) | .key] | sort | join(","))
      == "ai,docker,kubernetes,node,python"
  ' >/dev/null || fail "an entry without the host fields must render the neutral values: $rendered"

  # restricted = true renders, and an explicit empty toolchain list means core only.
  src="$(registered_src '"ai"' 'restricted = true
toolchains = []')"
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" || fail "the registered host render failed"
  printf '%s\n' "$rendered" | yq -e '
    .data.host.restricted == true and ([.data.toolchains[] | select(. == true)] | length) == 0
  ' >/dev/null || fail "restricted = true or toolchains = [] did not render: $rendered"
}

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

  # The darwin bootstrap, package install and OS-defaults scripts elevate only on
  # an unrestricted host; _sudo_keepalive_process_start lives in the helper alone.
  local script name
  for script in \
    home/.chezmoiscripts/os/darwin/run_onchange_before_10_bootstrap.sh.tmpl \
    home/.chezmoiscripts/os/darwin/run_onchange_before_20_install.sh.tmpl \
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

@test "an unregistered machine and a missing machine id both run free float" {
  local rendered defaults
  defaults="$(python3 -c 'import sys, tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1], "rb"))["defaults"]["toolchains"])))' "$REPO_ROOT/home/.chezmoidata/hosts.toml")"
  [ -n "$defaults" ] || fail "hosts.toml declares no default toolchains"
  # TOOLCHAINS unset is a real unset, not an exported-but-empty variable: the
  # latter is the core-only case. Same for the account overrides: unset is neutral.
  rendered="$(unset TOOLCHAINS AI_ACCOUNTS PERSONAL_APPS; DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '
    .data.secrets.age == false and .data.gpg.sign == "" and .data.gpg.encrypt == ""
    and (.data.host.ai_accounts | length) == 0
    and .data.host.personal_apps == false
    and .data.host.employer_settings == false
    and .data.host.corporate_ca == false
    and (.data.host | has("profile") | not)
  ' >/dev/null || fail "free float must keep age and GPG off and take the neutral host fields: $rendered"
  local have
  have="$(printf '%s\n' "$rendered" | yq -r '.data.toolchains | to_entries | map(select(.value)) | map(.key) | sort | join(" ")')"
  [ "$have" = "$defaults" ] || fail "TOOLCHAINS unset gave '$have', want the defaults '$defaults'"

  rendered="$(DOTFILES_MACHINE_ID= config_render)" || fail "the free-float render failed without a machine id"
  printf '%s\n' "$rendered" | yq -e '.data.secrets.age == false and .data.personal.name == "Change Me"' >/dev/null \
    || fail "no machine id must render free float: $rendered"
}

@test "free float reads TOOLCHAINS: empty means core only, names mean exactly those" {
  local rendered
  rendered="$(TOOLCHAINS= DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '[.data.toolchains[] | select(. == true)] | length == 0' >/dev/null \
    || fail "TOOLCHAINS empty must enable core only: $rendered"
  rendered="$(TOOLCHAINS="ai kubernetes" DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '
    ([.data.toolchains | to_entries[] | select(.value) | .key] | sort | join(","))
      == "ai,docker,kubernetes,node,python"
  ' >/dev/null || fail "TOOLCHAINS=ai kubernetes did not resolve to the named set: $rendered"
}

@test "free float reads AI_ACCOUNTS and PERSONAL_APPS: all means the catalog order, names mean exactly those" {
  local rendered want have
  want="$(python3 -c 'import sys, tomllib; print(",".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["account_order"]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  [ -n "$want" ] || fail "models.toml declares no ai.account_order"
  rendered="$(AI_ACCOUNTS=all DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  have="$(printf '%s\n' "$rendered" | yq -r '.data.host.ai_accounts | join(",")')"
  [ "$have" = "$want" ] || fail "AI_ACCOUNTS=all gave '$have', want the catalog order '$want'"
  rendered="$(AI_ACCOUNTS="github-copilot,cursor" PERSONAL_APPS=TRUE DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '
    (.data.host.ai_accounts | join(",")) == "github-copilot,cursor"
    and .data.host.personal_apps == true
    and .data.host.employer_settings == false
  ' >/dev/null || fail "a named account list and PERSONAL_APPS did not resolve: $rendered"
}

@test "an AI account the catalog does not know fails the render with its name" {
  run bash -c 'AI_ACCOUNTS=nope-not-an-account DOTFILES_MACHINE_ID=unregistered-machine chezmoi --source "$1" execute-template --init -f "$1/home/.chezmoi.yaml.tmpl" </dev/null' _ "$REPO_ROOT"
  [ "$status" -ne 0 ] || fail "an unknown AI account must fail the render"
  [[ "$output" == *"Unknown AI account: nope-not-an-account"* ]] || fail "the failure must name the account: $output"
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

@test "age-off free float manages no .age target" {
  local cfg="$BATS_TEST_TMPDIR/chezmoi.yaml" ignore="$BATS_TEST_TMPDIR/ignore" rendered
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '.data.secrets.age == false' >/dev/null || fail "free float must render with age off: $rendered"

  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" '{"secrets":{"age":false}}'
  grep -qxF '**/*.age' "$ignore" || fail "the age-off ignore file lacks the **/*.age catch-all"

  # The rendered hooks block really runs on managed, and its OS init step installs
  # tooling, so drop it with the cacheDir and list targets against a scratch home.
  printf '%s\n' "$rendered" | sed '/^cacheDir:/d;/^hooks:$/,/\.init\.sh"$/d' >"$cfg"
  run chezmoi --config "$cfg" --destination "$BATS_TEST_TMPDIR/home" managed
  [ "$status" -eq 0 ] || fail "chezmoi managed failed against the rendered config: $output"
  ! printf '%s\n' "$output" | grep -q '\.age$' \
    || fail "an age-off host manages an encrypted target: $(printf '%s\n' "$output" | grep '\.age$' | head -1)"
}

@test "roles, agent frontmatter and the account catalog hold their shared invariants" {
  local out="$BATS_TEST_TMPDIR/frontmatter" role account file manifest="$BATS_TEST_TMPDIR/frontmatter.tsv"
  mkdir -p "$out"
  : >"$manifest"
  # The roster and the accounts come from the shared data, never a list repeated here.
  local roles accounts
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  accounts="$(python3 -c '
import sys, tomllib
providers = tomllib.load(open(sys.argv[1], "rb"))["ai"]["providers"]
print(" ".join(a for a, spec in providers.items() if spec.get("preset")))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  [ -n "$roles" ] && [ -n "$accounts" ] || fail "the catalog carries no roles or no pi preset"

  # Claude renders the roster once: its model and effort come from roles.toml, not
  # from a pi preset.
  for role in $roles; do
    file="$out/claude-$role.md"
    render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/${role}.md.tmpl" "$file"
    printf 'claude\t-\t%s\t%s\n' "$role" "$file" >>"$manifest"
  done
  # pi renders a subagent file per role but the orchestrator (the main session is
  # APPEND_SYSTEM.md). Each preset account is a case of its own: said alone, a host
  # makes it the default, so its routes are what the role files write.
  for account in $accounts; do
    for role in $roles; do
      [ "$role" = orchestrator ] && continue
      file="$out/pi-$account-$role.md"
      render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" "{\"host\":{\"ai_accounts\":[\"$account\"]}}"
      printf 'pi\t%s\t%s\t%s\n' "$account" "$role" "$file" >>"$manifest"
    done
  done
  # A host with no preset account omits the model and thinking rather than guessing.
  file="$out/pi-none-worker.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/worker.md.tmpl" "$file" '{"host":{"ai_accounts":[]}}'
  printf 'pi\tnone\tworker\t%s\n' "$file" >>"$manifest"

  python3 - "$REPO_ROOT" "$manifest" "$HOME" <<'PY'
import pathlib, sys, tomllib

root, manifest, home = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
npm_root = f"{home}/.config/pi/agent/npm/node_modules"
ai = root / "home/.chezmoidata/ai"
roles = tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"]
catalog = tomllib.loads((ai / "models.toml").read_text())["ai"]
providers, order = catalog["providers"], catalog["account_order"]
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


# The catalog is the only vocabulary both sides share: every ordered id has a
# provider table, every provider is orderable, and a preset route names a served
# model at an effort that model takes.
problems += [f"{n} is ordered without a provider table" for n in order if n not in providers]
problems += [f"provider {n} is missing from ai.account_order" for n in providers if n not in order]
for name, spec in providers.items():
    preset = spec.get("preset", {})
    routes = {r: s for r, s in preset.items() if r not in ("name", "pi_only")}
    if preset and spec.get("claude_only"):
        problems.append(f"{name} is claude_only but carries a pi preset")
    if preset and set(routes) != set(roles):
        problems.append(f"{name}.preset covers {sorted(routes)}, roster is {sorted(roles)}")
    served = {m["id"]: m for m in spec.get("models", [])}
    for role_name, route in routes.items():
        prov, rest = route.split("/", 1)
        mid, _, thinking = rest.rpartition(":")
        if prov not in (name, spec.get("pi_alias", name)):
            problems.append(f"{name}.preset.{role_name} routes through {prov}, neither the account nor its alias")
        if spec.get("kind") == "openai-compatible":
            if mid not in served:
                problems.append(f"{name}.preset.{role_name} references unserved model {mid}")
            elif served[mid].get("efforts") and thinking not in served[mid]["efforts"]:
                problems.append(f"{name}/{mid} on {role_name} asks thinking={thinking}, model takes {served[mid]['efforts']}")
        elif mid not in spec.get("enabled_models", []):
            problems.append(f"{name}.preset.{role_name} references unlisted model {mid}")

# A worker role without a key here renders no extensions at all, and nothing about
# that failure is visible in the output, so a new role must fail this instead.
missing = sorted(set(roles) - {"orchestrator"} - set(pi.get("role_extensions", {})))
if missing:
    problems.append(f"roles with no role_extensions key: {', '.join(missing)}")
for role, rd in roles.items():
    if "tools" in rd:
        problems.append(f"{role} declares tools in data; the list is literal in the agent file")
    if not rd["claude"]["model"] or not rd["claude"]["effort"]:
        problems.append(f"{role} has no claude model or effort")
    problems += [f"{role} references unknown skill {s}" for s in rd.get("skills", []) if s != "*" and s not in shared_skills]
    problems += [f"{role} references unknown MCP {m}" for m in rd.get("mcps", []) if m not in mcp]

# Every rendered file is the grant: its tools are the list written literally in
# that role's own template, its extensions are the role's own absolute entries,
# and its routing is the first preset account's route for that role.
for row in pathlib.Path(manifest).read_text().splitlines():
    harness, account, role, path = row.split("\t")
    where = f"{harness}/{account}/{role}"
    src = root / ROLE_FILES[harness].format(role=role)
    tools = list_field(path, "tools") or []
    declared = list_field(src, "tools")
    if declared is None:
        # The manager IS Claude's main session, where a tools: allowlist would strip
        # Agent and end delegation, so it denies the axes it must not reach instead.
        denied = {t.lower() for t in (list_field(path, "disallowedTools") or [])}
        if not denied & {"edit", "write", "notebookedit"} or not {"websearch", "webfetch"} <= denied:
            problems.append(f"{where}: manager mode does not deny the write and web verbs: {sorted(denied)}")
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

    if harness != "pi":
        if list_field(path, "model") != [roles[role]["claude"]["model"]] or list_field(path, "effort") != [roles[role]["claude"]["effort"]]:
            problems.append(f"{where}: model or effort is not roles.toml's")
        continue
    exts = list_field(path, "extensions")
    want = [extension(e) for e in pi.get("role_extensions", {}).get(role, [])]
    if exts is None:
        problems.append(f"{where}: no extensions: key, so pi-subagents loads every ambient extension")
    elif exts != want:
        problems.append(f"{where}: extensions {exts} != granted {want}")
    if account == "none":
        if list_field(path, "model") is not None or list_field(path, "thinking") is not None:
            problems.append(f"{where}: a host with no preset account must omit model and thinking")
        continue
    ref, _, level = providers[account]["preset"][role].rpartition(":")
    if list_field(path, "model") != [ref]:
        problems.append(f"{where}: model {list_field(path, 'model')} != preset route {ref}")
    if list_field(path, "thinking") != [f'"{level}"']:
        problems.append(f"{where}: thinking {list_field(path, 'thinking')} != preset level {level}")

if problems:
    sys.exit("\n".join(problems))
PY
}

@test "the shared orchestrator body names the roster and carries the delegation rules in both harnesses" {
  local out="$BATS_TEST_TMPDIR/orch" role roles
  mkdir -p "$out"
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(r for r in tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"] if r != "orchestrator")))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/orchestrator.md.tmpl" "$out/claude.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/APPEND_SYSTEM.md.tmpl" "$out/pi.md"

  # Both copies carry the shared body's decisions.
  local f
  for f in "$out/claude.md" "$out/pi.md"; do
    grep -Fq 'exit code is the verdict' "$f" || fail "$(basename "$f") is missing the gate rule"
    grep -Fq 'Delegate every edit' "$f" || fail "$(basename "$f") is missing the always-delegate-edits rule"
    grep -Fq 'parallelism, isolation' "$f" || fail "$(basename "$f") is missing the spawn-vs-inline rule"
    ! grep -Eq '@(fixer|oracle|verifier)' "$f" || fail "$(basename "$f") names a retired role"
    for role in $roles; do
      grep -Fq "**$role**" "$f" || fail "$(basename "$f") does not name the $role role"
    done
  done

  grep -Fq 'No web tools here' "$out/pi.md" || fail "the pi prompt is missing the researcher delegation rule"
  # ask_user_question rejects a batch outside 1-4 and an option set outside 2-4.
  grep -Fq 'an array of 1–4 entries' "$out/pi.md" || fail "the pi prompt is missing the ask_user_question arity rule"
  # A dead preset endpoint must be routed around, not sat on: /preset is a user
  # command, so the prompt sends the model to the user and relaunches the child.
  grep -Fq 'ask the user to run' "$out/pi.md" || fail "the pi prompt is missing the preset fallback rule"
  grep -Fq 'explicit `model` from another preset' "$out/pi.md" || fail "the pi prompt is missing the child relaunch rule"
  ! grep -Fq 'switch with `/preset' "$out/pi.md" || fail "the pi prompt tells the model to run /preset itself"
  ! grep -Eiq 'web_search|web_fetch|fetch_content|get_search_content|source_check|WebSearch|WebFetch' "$out/pi.md" \
    || fail "the pi orchestrator guidance names a web tool"
}

@test "the managed Claude settings and the read-only DCG copy hold the same keys" {
  local out="$BATS_TEST_TMPDIR/claude-managed"
  mkdir -p "$out"
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$out/dcg-settings.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/dcg-managed.json"

  jq -e '.agent == "orchestrator" and .disableAllHooks == false and (.hooks.PreToolUse | length > 0)
    and (.fallbackModel | type == "array") and (has("mcpServers") | not)' "$out/settings.json" >/dev/null \
    || fail "the managed Claude settings lost a key: $(cat "$out/settings.json")"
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
}

@test "the local model catalog and the llama.cpp preset follow the host's arch and llm_model" {
  local out="$BATS_TEST_TMPDIR/local" want_default
  mkdir -p "$out"
  want_default="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["local"]["models"][0]["id"])' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"

  # One catalog for both engines: every model carries its mlx and its gguf artifact.
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$out/config.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '
    (.port > 0) and (.models | length > 0)
    and all(.models[]; (.mlx.repo | length > 0) and (.gguf.repo | length > 0))
  ' "$out/config.json" >/dev/null || fail "the local catalog is not complete: $(cat "$out/config.json")"
  # A host with no llm_model takes the catalog's first model; its own wins.
  [ "$(jq -r .default_model "$out/config.json")" = "$want_default" ] || fail "a host without llm_model did not fall back to the catalog's first model"
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$out/host.json" '{"host":{"arch":"amd64","llm_model":"qwen3-coder-30b-a3b","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.default_model == "qwen3-coder-30b-a3b"' "$out/host.json" >/dev/null || fail "the host's own llm_model did not win"

  # llama.cpp hosts render the router preset and preload the host's model; an omlx
  # host (darwin/arm64) renders nothing and exports its own model dir instead.
  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$out/models.ini" '{"host":{"arch":"amd64","llm_model":"qwen3-coder-30b-a3b","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"ai":true}}'
  grep -Fq 'version = 1' "$out/models.ini" || fail "the llama.cpp preset has no version header"
  awk '/^\[/ { sec = $0 } /load-on-startup = true/ && sec == "[qwen3-coder-30b-a3b]" { found = 1 } END { exit !found }' \
    "$out/models.ini" || fail "the host's llm_model is not the preset's startup model"
  [ "$(grep -c 'load-on-startup = true' "$out/models.ini")" -eq 1 ] || fail "more than one preset model claims startup"
  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$out/models-arm.ini" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"ai":true}}'
  [ ! -s "$out/models-arm.ini" ] || fail "an omlx host must render no llama.cpp preset"

  render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/exports-arm.sh" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  grep -Fq 'export OMLX_MODEL_DIR=' "$out/exports-arm.sh" || fail "an omlx host lacks its model dir export"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/exports-intel.sh" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"}}}'
  grep -Fq 'export LLAMA_CPP_MODELS_PRESET=' "$out/exports-intel.sh" || fail "a llama.cpp host lacks its preset export"
  sh -n "$out/exports-intel.sh"
}

@test "pi settings are built from the host's accounts: default, tuning, models and packages" {
  local out="$BATS_TEST_TMPDIR/pi-accounts" local_models
  mkdir -p "$out"
  local_models="$(python3 -c 'import json,sys,tomllib; print(json.dumps(["local/"+m["id"] for m in tomllib.load(open(sys.argv[1],"rb"))["ai"]["local"]["models"]]))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]}}'

  # The home host: home-ai is first and has a preset, so its orchestrator route and
  # its tuning are the session's default.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/home.json" "$home_accts"
  jq -e '.defaultProvider == "home-ai" and .defaultModel == "qwen3.8-flash-next"
    and .defaultThinkingLevel == "medium" and .cacheWarming == "off" and (has("notices") | not)' "$out/home.json" >/dev/null \
    || fail "the home host's default account did not supply the default model and tuning"
  # Compaction reserves cover the default model plus every local model.
  jq -e '(.compaction.modelOverrides | keys | sort)
    == ["home-ai/qwen3.8-flash-next","local/qwen3-coder-30b-a3b","local/qwen3.5-9b"]' "$out/home.json" >/dev/null \
    || fail "the home host's compaction reserves do not cover its models: $(jq -c .compaction.modelOverrides "$out/home.json")"
  # The reserve is per account, so the union must cover a non-default account's
  # own model too: copilot is the default here, and its local reserve is the one
  # every local model carries.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/mixed.json" '{"host":{"ai_accounts":["github-copilot","home-ai"]}}'
  jq -e '.defaultProvider == "github-copilot"
    and .compaction.modelOverrides == {
      "home-ai/qwen3.8-flash-next": {"keepRecentTokens":24000,"reserveTokens":65536},
      "local/qwen3.5-9b": {"keepRecentTokens":20000,"reserveTokens":8192},
      "local/qwen3-coder-30b-a3b": {"keepRecentTokens":20000,"reserveTokens":8192}}' "$out/mixed.json" >/dev/null \
    || fail "compaction reserves are not every listed account's own model plus the default account's local reserve: $(jq -c .compaction.modelOverrides "$out/mixed.json")"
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

  # The employer host: github-copilot is the default, cursor's package follows it,
  # and nothing from home-ai renders.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '.defaultProvider == "github-copilot" and .defaultModel == "gpt-6.1-terra"
    and .defaultThinkingLevel == "high" and .cacheWarming == "streaming"' "$out/employer.json" >/dev/null \
    || fail "the employer host's default account did not supply the default model and tuning"
  jq -e '.notices == {"cacheMisses":true,"compactionCosts":true,"reasoningDrops":true}' "$out/employer.json" >/dev/null \
    || fail "the employer host's notices are not the default account's"
  jq -e '[.packages[] | select(type == "object") | .source] | index("npm:pi-cursor-sdk") != null' "$out/employer.json" >/dev/null \
    || fail "the employer host is missing the cursor account's package"
  jq -e '.enabledModels | map(startswith("home-ai/")) | any | not' "$out/employer.json" >/dev/null \
    || fail "the employer host enabled a home-ai model"
  jq -e '.enabledModels | index("cursor/grok-4.7-500k") != null' "$out/employer.json" >/dev/null \
    || fail "the cursor account's models are not selectable"

  # An account ordered after another is the default only when it is the first that
  # has a preset: deepseek has none, so home-ai still wins when listed second.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/late.json" '{"host":{"ai_accounts":["deepseek","anthropic","home-ai"]}}'
  jq -e '.defaultProvider == "home-ai"' "$out/late.json" >/dev/null || fail "the first account with a preset is not the default"
  # Only this fixture lists anthropic, so only here does the absence prove that a
  # claude_only account contributed nothing to pi's model list.
  jq -e '.enabledModels | map(startswith("anthropic/")) | any | not' "$out/late.json" >/dev/null \
    || fail "a claude_only account reached pi's model list"

  # The catalog's account_order puts github-copilot before cursor, so cursor as the
  # default proves the host's own list wins over the catalog's ordering.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/host-order.json" '{"host":{"ai_accounts":["cursor","github-copilot"]}}'
  jq -e '.defaultProvider == "cursor" and .defaultModel == "grok-4.7"' "$out/host-order.json" >/dev/null \
    || fail "the catalog's account order overrode the host's account list"

  # A host with no accounts sets none of the account-derived keys, so pi falls back
  # to its own defaults, and still gets the local models and the base packages.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/none.json" '{"host":{"ai_accounts":[]}}'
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
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]}}'

  # The lean-preset extension reads presets.json for /preset and for the route it
  # stamps on subagent launches, so every role needs a pi-provider route.
  render_with_data "$presets" "$out/home.json" "$home_accts"
  jq -e --argjson roles "$roles" '
    (all(.[]; keys | sort == $roles))
    and (all(.[][]; test("^[^/:]+/[^:]+:[^:]+$")))
    and (all(.[]; (has("pi_only") or has("name")) | not))
    and ([.. | strings] | map(select(test("^(anthropic|opencode-zen)/"))) | length == 0)
  ' "$out/home.json" >/dev/null || fail "the pi presets.json invariants failed on the home host"
  [ "$(jq -r 'keys | join(",")' "$out/home.json")" = "home-ai,opencode-go" ] \
    || fail "the home host presets are not home-ai and opencode-go: $(jq -c 'keys' "$out/home.json")"
  render_with_data "$presets" "$out/employer.json" '{"host":{"ai_accounts":["github-copilot","cursor"]}}'
  jq -e --argjson roles "$roles" '(all(.[]; keys | sort == $roles)) and (keys | sort == ["copilot","cursor"])' \
    "$out/employer.json" >/dev/null || fail "the employer host presets are not copilot and cursor"

  # No account with a preset renders an empty table, and the claude_only lane never
  # contributes one.
  render_with_data "$presets" "$out/none.json" '{"host":{"ai_accounts":[]}}'
  jq -e '. == {}' "$out/none.json" >/dev/null || fail "a host with no accounts must render no preset"
  render_with_data "$presets" "$out/late.json" '{"host":{"ai_accounts":["anthropic","home-ai"]}}'
  jq -e 'keys == ["home-ai"]' "$out/late.json" >/dev/null || fail "the claude_only lane contributed a preset"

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

@test "pi extensions and presets.json are managed files" {
  toolchain_enabled pi || skip "pi toolchain disabled"
  local managed f
  managed="$(chezmoi --source "$REPO_ROOT" managed)"
  for f in .config/pi/agent/extensions/lean-footer/index.ts .config/pi/agent/extensions/lean-preset/index.ts \
    .config/pi/agent/extensions/lean-usage/index.ts .config/pi/agent/presets.json; do
    printf '%s\n' "$managed" | grep -Fqx "$f" || fail "a pi file is not managed: $f"
  done
}

@test "harness modify_ templates keep user keys, enforce managed keys and drop denied keys" {
  local out="$BATS_TEST_TMPDIR/modify"
  mkdir -p "$out"
  local home_accts='{"host":{"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]}}'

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
  jq -e '.userNote == "keep-me" and .defaultModel == "qwen3.8-flash-next" and .extensions == ["-builtin:llama.cpp"]
    and (has("bashMode") | not) and (.compaction | keys == ["modelOverrides"])
    and (.compaction.modelOverrides | to_entries | all(.value | keys | sort == ["keepRecentTokens","reserveTokens"]))
    and (has("enableInstallTelemetry") | not) and (has("powerline") | not) and (.retry == {"provider":{"maxRetries":3}})
    and (has("theme") | not) and (has("warnings") | not) and (has("notices") | not)' \
    "$out/pi.json" >/dev/null || fail "the pi modify did not merge as managed-wins"
  # The employer host's default account declares notices, so a stale block is
  # replaced; the merge test above covers that. Nothing from home-ai renders.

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

@test "nono profiles render uniform credentials, deny_vars and OAuth scoping" {
  local agent out="$BATS_TEST_TMPDIR/nono"
  mkdir -p "$out"
  local data='{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin","layers":["darwin","macports"]},"ai_accounts":["home-ai","deepseek","google","openai","opencode-go","opencode-zen","openrouter"]}}'
  for agent in claude pi; do
    out="$BATS_TEST_TMPDIR/nono-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" "$data"
    jq -e --arg a "$agent" '
      .meta.name == $a
      and (.extends | index("nolabs-ai/" + $a) != null)
      and ((.filesystem.allow // []) | map(endswith("/.config/dcg")) | any | not)
      and ((.filesystem.read // []) | map(endswith("/.config/dcg")) | any)
      and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any)
      and ((.filesystem.read // []) | index("/opt/local") != null)
      and ((.filesystem.unix_socket_dir // []) | map(endswith("/.local/share/ssh/agent-join")) | any)
      and ((.filesystem.read_file // []) | map(endswith("/.config/worktrunk/config.toml")) | any)
      and ((.network.open_port // []) | index(7437) != null)
      and ((.network.open_port // []) | index(8321) != null)
      and ((.environment.deny_vars // []) | (index("*_TOKEN") != null and index("*_KEY") != null and index("*SECRET*") != null
        and index("DCG_*") != null and index("BW_*") != null and index("BWS_*") != null
        and index("PROTON_PASS_*") != null and index("OP_*") != null and index("SSH_AUTH_SOCK") != null))
      and .environment.case_insensitive_vars == true
      and (.network.custom_credentials.github_git | (.inject_mode == "basic_auth" and .upstream == "https://github.com"
        and .credential_key == "env://GITHUB_GIT_CREDENTIAL" and (.endpoint_rules | any(.method == "POST" and .path == "/*/*/git-receive-pack"))))
      and ((.filesystem.deny // []) | (map(endswith("/Library/Application Support/Bitwarden CLI")) | any))
    ' "$out" >/dev/null || fail "the intel darwin nono profile invariants failed for $agent"
  done

  # Claude keeps only the github routes (keychain login, no anthropic route); the
  # deepseek/openrouter/opencode provider phantoms route to pi only.
  jq -e '(.network.credentials // []) | sort == ["brave","deepseek","exa","github","github_git","opencode","openrouter"]' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null
  jq -e '(.network.credentials // []) | sort == ["github","github_git"]' "$BATS_TEST_TMPDIR/nono-claude.json" >/dev/null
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
  # The local endpoint is the listing account's own grant: it reaches this host
  # because home-ai is listed, not because any host runs the catalog's floor.
  jq -e '(.network.allow_domain // []) | index("infer01") != null' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "a host that lists home-ai was not granted its endpoint host"
  # CI log storage (GitHub's named Blob accounts) is deliberately not allowlisted,
  # and a multi-tenant apex stays exact: a customer-owned subdomain under one would
  # make the wildcard an exfiltration destination.
  for agent in claude pi; do
    jq -e '(.network.allow_domain // []) as $d
      | ($d | map(select(test("blob\\.core\\.windows\\.net"))) | length) == 0' \
      "$BATS_TEST_TMPDIR/nono-${agent}.json" >/dev/null || fail "$agent: no blob host may be allowlisted"
    jq -e '(.network.allow_domain // []) as $d
      | ($d | map(select(test("^\\*\\.(amazonaws\\.com|googleapis\\.com|aliyuncs\\.com|cloudfront\\.net|workers\\.dev|vercel\\.app|blob\\.core\\.windows\\.net)$"))) | length) == 0' \
      "$BATS_TEST_TMPDIR/nono-${agent}.json" >/dev/null || fail "$agent: a multi-tenant apex must not be wildcarded"
  done
  jq -e '(.environment.set_vars.GIT_CONFIG_NOSYSTEM == "1")
    and (.environment.set_vars.NPM_CONFIG_CACHE | contains("/.cache/sandbox-npm"))
    and (.environment.set_vars.UV_CACHE_DIR | contains("/.cache/sandbox-uv"))' "$BATS_TEST_TMPDIR/nono-pi.json" >/dev/null \
    || fail "the pi profile's sandbox caches are not redirected"

  # An account's endpoint host reaches only the hosts that list it, and sessions
  # live in the state dir, which must be a write grant.
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/pi.json.tmpl" "$BATS_TEST_TMPDIR/nono-employer.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"ai_accounts":["github-copilot","cursor"]}}'
  jq -e '(.network.allow_domain // []) | index("infer01") == null' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "a host that does not list home-ai was granted its endpoint host"
  # The exemption is additive: a host that does not list home-ai gets no key, and
  # the blanket *_KEY deny survives on every profile either way.
  jq -e '(. | has("env_credentials") | not)
    and ((.environment.deny_vars // []) | index("*_KEY") != null)' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the employer pi profile dropped the *_KEY deny or rendered a home-ai key"
  jq -e --arg p "$HOME/.local/state/pi" '(.filesystem.allow // []) | index($p) != null' "$BATS_TEST_TMPDIR/nono-employer.json" >/dev/null \
    || fail "the rendered pi profile filesystem.allow lacks $HOME/.local/state/pi"
}

@test "claude managed settings and the claude nono profile flatten the same egress domains" {
  # ai/claude/settings.json and base/ai/sandbox/render-profile each flatten the
  # allow_domain list, so only this compares them: both account lists, the floor
  # alone and the floor plus an account's endpoint host.
  local accounts data claude nono i=0
  for accounts in '[]' '["home-ai","deepseek"]'; do
    i=$((i + 1))
    data="{\"host\":{\"arch\":\"arm64\",\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"},\"ai_accounts\":$accounts}}"
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$BATS_TEST_TMPDIR/domains-claude-$i.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/claude.json.tmpl" "$BATS_TEST_TMPDIR/domains-nono-$i.json" "$data"
    claude="$(jq -c '.sandbox.network.allowedDomains | sort' "$BATS_TEST_TMPDIR/domains-claude-$i.json")" \
      || fail "the claude managed settings rendered no sandbox.network.allowedDomains"
    nono="$(jq -c '.network.allow_domain | sort' "$BATS_TEST_TMPDIR/domains-nono-$i.json")" \
      || fail "the claude nono profile rendered no network.allow_domain"
    [ "$claude" = "$nono" ] \
      || fail "egress domains diverged on $accounts: $(jq -c -n --argjson a "$claude" --argjson b "$nono" '{claude_only: ($a - $b), nono_only: ($b - $a)}')"
  done
  # The endpoint host is the account's, so the floor-only render (1) lacks it and
  # the render that lists home-ai (2) carries it: neither answer is vacuous.
  jq -e '.sandbox.network.allowedDomains | index("infer01") == null' "$BATS_TEST_TMPDIR/domains-claude-1.json" >/dev/null \
    || fail "the floor-only host was granted home-ai's endpoint host"
  jq -e '.sandbox.network.allowedDomains | index("infer01") != null' "$BATS_TEST_TMPDIR/domains-claude-2.json" >/dev/null \
    || fail "a host that lists home-ai was denied its endpoint host"
}

@test "the Claude desktop sandbox renders on darwin and stays off on linux" {
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-darwin.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true and .sandbox.autoAllowBashIfSandboxed == true
    and (.sandbox.filesystem.denyRead | map(endswith("/.ssh")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/age")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/Library/Keychains")) | any)
    and (.sandbox.filesystem.denyRead | map(endswith("/.config/gh/hosts.yml")) | any | not)
    and (.sandbox.network.allowedDomains | length > 10)
    and (.autoMode.environment | join(" ") | contains("nono") | not)' "$BATS_TEST_TMPDIR/claude-darwin.json" >/dev/null \
    || fail "the darwin Claude sandbox block is wrong: $(jq -c .sandbox "$BATS_TEST_TMPDIR/claude-darwin.json")"

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-linux.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"}}}'
  jq -e '.sandbox.enabled == false and .autoMode.environment == ["$defaults"]' "$BATS_TEST_TMPDIR/claude-linux.json" >/dev/null \
    || fail "the linux Claude settings enabled the built-in sandbox"
}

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

  # settings.json is JSONC, so comments and trailing commas must parse.
  render_modify_with_stdin "$src" '{
  // keep me
  "my.userKey": 1, /* inline */
}' "$out/jsonc.json"
  jq -e '."my.userKey" == 1 and ."editor.tabSize" == 2' "$out/jsonc.json" >/dev/null \
    || fail "JSONC stdin with comments did not parse"

  # Truncated JSONC must fail loudly rather than silently resetting user settings.
  run bash -c 'printf "%s" "{\"my.userKey\": 1" | chezmoi --source "$1" execute-template --with-stdin -f "$2"' _ "$REPO_ROOT" "$src"
  [ "$status" -ne 0 ] || fail "malformed JSONC stdin was accepted silently"
  [[ "$output" == *fromJsonc* ]] || fail "malformed JSONC stdin failed outside fromJsonc: $output"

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
    employer_settings: false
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

  # The switch sets are the host fields: both variants archive on the Ubuntu
  # desktop cell, and every other cell archives with the personal one.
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
        override="$(jq -cn --arg family "$family" --arg id "$id" --arg arch "$arch" \
          --arg htype "$htype" --arg variant "$variant" \
          '{host:{arch:$arch,distro:{family:$family,id:$id,layers:[$id]},type:$htype,
            personal_apps:($variant == "personal"), employer_settings:($variant == "employer")}}')"
        if ! out="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" \
          archive --exclude=externals --output /dev/null 2>&1)"; then
          printf 'archive failed for %s/%s/%s/%s: %s\n' "$id" "$arch" "$htype" "$variant" "$out" >"$err_f"
          exit 1
        fi
        chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" managed \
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

@test "each distro resolves to one whitelisted script directory with one install body" {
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
    override="$(jq -cn --arg family "$family" --arg id "$scripts" --argjson layers "[$layers]" \
      '{host: {distro: {family: $family, id: $id, layers: $layers}, type: "desktop"}}')"
    render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$out/$name.ignore" "$override"
    [ "$(grep -c '^!\.chezmoiscripts/os/' "$out/$name.ignore")" -eq 1 ] \
      || fail "$name whitelists more than one OS script directory: $(grep '^!\.chezmoiscripts/os/' "$out/$name.ignore")"
    grep -qxF "!.chezmoiscripts/os/$scripts/**" "$out/$name.ignore" \
      || fail "$name does not whitelist its own scripts directory: $(cat "$out/$name.ignore")"

    # One install script ships for that directory, and archlinux has no bootstrap
    # phase at all, so it must ship none rather than an empty one.
    local want_boot=1
    [ "$name" = archlinux ] && want_boot=0
    [ "$(find "$REPO_ROOT/home/.chezmoiscripts/os/$scripts" -name 'run_onchange_before_10_bootstrap.sh.tmpl' | wc -l | tr -d ' ')" -eq "$want_boot" ] \
      || fail "$scripts ships $want_boot bootstrap script(s)"
    [ "$(find "$REPO_ROOT/home/.chezmoiscripts/os/$scripts" -name 'run_onchange_before_20_install.sh.tmpl' | wc -l | tr -d ' ')" -eq 1 ] \
      || fail "$scripts does not ship exactly one install script"

    # Each distro renders its own body behind the shared header, and only the
    # macports host carries the MacPorts installer.
    chezmoi --source "$REPO_ROOT" execute-template --override-data "$override" \
      -f "$REPO_ROOT/home/.chezmoiscripts/os/$scripts/run_onchange_before_20_install.sh.tmpl" >"$out/$name-install.sh" \
      || fail "$name install script failed to render"
    [ "$(head -n 1 "$out/$name-install.sh")" = '#!/usr/bin/env bash' ] \
      || fail "$name install script does not start with the shared header"
    # The body is the distro's own installer, not a line count: the shared header
    # and the darwin brewfile alone would satisfy a size check with no install in it.
    grep -Fq "$installer" "$out/$name-install.sh" \
      || fail "$name install script does not run '$installer': $(cat "$out/$name-install.sh")"
    [ "$name" = archlinux ] && continue
    chezmoi --source "$REPO_ROOT" execute-template --override-data "$override" \
      -f "$REPO_ROOT/home/.chezmoiscripts/os/$scripts/run_onchange_before_10_bootstrap.sh.tmpl" >"$out/$name-bootstrap.sh" \
      || fail "$name bootstrap script failed to render"
    [ "$(grep -c . "$out/$name-bootstrap.sh")" -gt 3 ] || fail "$name bootstrap script has no body"
    if [ "$name" = macports ]; then
      grep -Fq 'MACPORTS_VERSION' "$out/$name-bootstrap.sh" || fail "the macports host lost the MacPorts installer"
    else
      ! grep -q 'MACPORTS_VERSION' "$out/$name-bootstrap.sh" || fail "a non-macports host rendered the MacPorts installer"
    fi
  done
}

@test "the personal apps layer joins the Brewfile only on a host that installs it" {
  local out="$BATS_TEST_TMPDIR/brewfile-personal" flag
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  mkdir -p "$out"
  # The darwin casks are selected by arch and toolchain, and CI applies core only,
  # so the fixture states the cloud toolchain azure-cli is gated on.
  for flag in true false; do
    render_with_data "$tmpl" "$out/$flag" \
      "{\"host\":{\"arch\":\"arm64\",\"interactive\":true,\"personal_apps\":$flag,\"distro\":{\"family\":\"darwin\",\"id\":\"darwin\"}},\"toolchains\":{\"cloud\":true}}"
  done

  grep -Fq 'cask "azure-cli"' "$out/true" || fail "a personal host lost the darwin casks: $(cat "$out/true")"
  grep -Fq 'cask "ghostty"' "$out/true" || fail "a personal host lost its personal casks: $(cat "$out/true")"
  grep -Fq 'mas "Amphetamine", id: 937984704' "$out/true" || fail "a personal host lost its App Store apps: $(cat "$out/true")"
  grep -Fq 'cask "azure-cli"' "$out/false" || fail "an employer host lost the darwin casks: $(cat "$out/false")"
  ! grep -q 'cask "ghostty"' "$out/false" || fail "an employer host installed the personal casks"
  ! grep -q '^mas ' "$out/false" || fail "an employer host installed App Store apps: $(cat "$out/false")"
}

@test "the Ubuntu apt repos pin their arch so 26.04 never asks for an amd64v3 index" {
  local arch out git_core docker
  # 26.04 asks apt for an x86-64-v3 index the git-core PPA does not publish and
  # aborts on that 404, so both repo lines pin an arch; git-core is amd64-only
  # because it is an x86 PPA an arm host must not ask for.
  for arch in amd64 arm64; do
    out="$(chezmoi --source "$REPO_ROOT" execute-template \
      --override-data "{\"host\":{\"arch\":\"$arch\",\"distro\":{\"family\":\"linux\",\"id\":\"ubuntu\",\"layers\":[\"ubuntu\"]}},\"toolchains\":{\"docker\":true}}" \
      -f "$REPO_ROOT/home/.chezmoiscripts/os/ubuntu/run_onchange_before_10_bootstrap.sh.tmpl")"
    git_core="$(printf '%s\n' "$out" | grep 'ppa.launchpadcontent.net/git-core' || true)"
    docker="$(printf '%s\n' "$out" | grep 'download.docker.com/linux/ubuntu' || true)"
    [ -n "$git_core" ] && [ -n "$docker" ] || fail "the Ubuntu bootstrap lost a repo on $arch: $out"
    [[ "$git_core" == *'deb [arch=amd64] '* ]] || fail "the git-core PPA is not pinned to amd64 on $arch: $git_core"
    [[ "$docker" == *'deb [arch='* ]] || fail "the Docker repo carries no arch pin on $arch: $docker"
  done
}

@test "the Claude gopls plugin follows toolchains.golang in the settings and the manifest" {
  local out="$BATS_TEST_TMPDIR/claude-go"
  mkdir -p "$out"
  local flag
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
}

@test "Colima follows the kubernetes toolchain" {
  local out="$BATS_TEST_TMPDIR/colima"
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_colima/exact__templates/default.yaml.tmpl"
  mkdir -p "$out"
  render_with_data "$tmpl" "$out/on.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":true}}'
  yq -o=json "$out/on.yaml" | jq -e '.kubernetes.enabled == true and (.kubernetes.k3sArgs | length == 0)
    and .rosetta == true and .vmType == "vz"' >/dev/null || fail "a kubernetes host lost its k3s or vm settings"
  render_with_data "$tmpl" "$out/off.yaml" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"}},"toolchains":{"kubernetes":false}}'
  yq -o=json "$out/off.yaml" | jq -e '.kubernetes.enabled == false and .rosetta == false' >/dev/null \
    || fail "a host without the kubernetes toolchain enabled k3s"
  # A non-darwin host renders nothing: colima is a macOS runtime, and the ignore
  # file drops the whole directory there, so a lone trailing newline is fine.
  render_with_data "$tmpl" "$out/linux.yaml" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"}},"toolchains":{"kubernetes":false}}'
  ! grep -q . "$out/linux.yaml" || fail "a Linux host rendered a colima template: $(cat "$out/linux.yaml")"
}

@test "the corporate CA bundle, the Java trust and the Colima CA provision render only on a flagged host" {
  local out="$BATS_TEST_TMPDIR/ca" flag
  local script="$REPO_ROOT/home/.chezmoiscripts/os/darwin/run_onchange_after_15_setup-ca-bundle.sh.tmpl"
  local exports="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ca-bundle.sh.tmpl"
  local colima="$REPO_ROOT/home/private_dot_config/exact_colima/exact__templates/default.yaml.tmpl"
  mkdir -p "$out"

  for flag in true false; do
    render_with_data "$script" "$out/bundle-$flag.sh" "{\"host\":{\"corporate_ca\":$flag}}"
    render_with_data "$exports" "$out/exports-$flag.sh" "{\"host\":{\"corporate_ca\":$flag}}"
  done

  grep -q 'ca-bundle.pem' "$out/bundle-true.sh" && grep -q 'trust-settings-export' "$out/bundle-true.sh" \
    || fail "a flagged host must keep building the bundle from the system keychains with the distrust filter"
  grep -q 'KeychainStore-ROOT' "$out/exports-true.sh" || fail "a flagged host must point the JVM at the keychain"
  grep -q 'trustStore=NONE' "$out/exports-true.sh" || fail "a flagged host must not point the JVM at a PEM truststore"
  grep -q 'SSL_CERT_FILE' "$out/exports-true.sh" || fail "a flagged host must export the TLS variables"
  render_with_data "$colima" "$out/colima-true.yaml" '{"host":{"arch":"arm64","corporate_ca":true,"distro":{"family":"darwin","id":"darwin"}}}'
  grep -q 'ca-bundle.pem' "$out/colima-true.yaml" || fail "a flagged host must provision the CA bundle into the Colima VM"

  [ ! -s "$out/exports-false.sh" ] || fail "an unflagged host must export nothing: $(cat "$out/exports-false.sh")"
  ! grep -q 'ca-bundle.pem' "$out/bundle-false.sh" || fail "an unflagged host must not build a bundle"
  grep -q 'exit 0' "$out/bundle-false.sh" || fail "an unflagged host must still render a valid no-op script"
  render_with_data "$colima" "$out/colima-false.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"}}}'
  ! grep -q 'provision' "$out/colima-false.yaml" || fail "an unflagged host must not provision a CA bundle into the VM"
}

@test "employer settings pick the work variants only on a host that flags them" {
  local out="$BATS_TEST_TMPDIR/employer" flag
  local maven_cfg="$BATS_TEST_TMPDIR/employer-maven.yaml" maven_personal
  local buildkitd="$REPO_ROOT/home/private_dot_config/exact_docker/exact_buildkitd/symlink_buildkitd.toml.tmpl"
  local sshignore="$REPO_ROOT/home/private_dot_config/exact_private_ssh/exact_config.d/.chezmoiignore.tmpl"
  local goproxy="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/work.sh.tmpl"
  local maven="$REPO_ROOT/home/private_dot_config/exact_maven/settings.xml.tmpl"
  mkdir -p "$out"

  for flag in true false; do
    render_with_data "$buildkitd" "$out/buildkitd-$flag.toml" "{\"host\":{\"employer_settings\":$flag}}"
    render_with_data "$sshignore" "$out/ignore-$flag" "{\"host\":{\"employer_settings\":$flag}}"
    render_with_data "$goproxy" "$out/goproxy-$flag.sh" "{\"host\":{\"employer_settings\":$flag}}"
  done

  grep -Fqx './buildkitd.work.toml' "$out/buildkitd-true.toml" || fail "a flagged host does not link the work buildkitd config"
  grep -Fqx './buildkitd.personal.toml' "$out/buildkitd-false.toml" || fail "an unflagged host does not link its own buildkitd config"
  grep -Fqx 'personal.conf' "$out/ignore-true" || fail "a flagged host does not ignore its personal ssh config"
  grep -Fqx 'work.conf' "$out/ignore-false" || fail "an unflagged host does not ignore the employer ssh config"
  grep -Fqx 'export GOPROXY=direct' "$out/goproxy-true.sh" || fail "a flagged host does not export GOPROXY"
  # The template's if/end trims leave one newline, so the gate shows as no
  # non-blank line rather than an empty file.
  ! grep -q . "$out/goproxy-false.sh" || fail "an unflagged host exports GOPROXY: $(cat "$out/goproxy-false.sh")"

  # The work block is the encrypted file and the test environment holds no age key,
  # so the decrypted content is not assertable here: the gate is what this case
  # owns. The explicit fixture config keeps that verdict off the runner's chezmoi
  # config, whose encryption setting and age binary must not decide the outcome.
  cat >"$maven_cfg" <<EOF
data:
  host:
    arch: "arm64"
    distro:
      family: "darwin"
      id: "darwin"
      layers: ["darwin", "macports"]
    home: "$BATS_TEST_TMPDIR/home"
    source: "$REPO_ROOT/home"
    type: "desktop"
    employer_settings: false
  secrets:
    age: false
EOF

  # Age off: the gate cannot fire, so the employer flag adds nothing.
  run chezmoi --config "$maven_cfg" --source "$REPO_ROOT" \
    --override-data '{"host":{"employer_settings":true}}' execute-template -f "$maven"
  [ "$status" -eq 0 ] || fail "an age-less host failed the maven render: status $status, output: $(printf '%s\n' "$output" | head -5)"
  maven_personal="$output"
  printf '%s\n' "$maven_personal" >"$out/maven-personal.xml"
  grep -Fq '<localRepository>' "$out/maven-personal.xml" \
    || fail "an age-less host lost the maven local repository: status $status, output: $(printf '%s\n' "$maven_personal" | head -5)"
  python3 - "$out/maven-personal.xml" <<'PY' \
    || fail "an age-less host rendered a work block: status $status, output: $(printf '%s\n' "$maven_personal" | head -5)"
import sys, xml.etree.ElementTree as ET
have = [child.tag.split("}")[-1] for child in ET.parse(sys.argv[1]).getroot()]
assert have == ["localRepository"], have
PY

  # Age on but unflagged: still the personal settings, so the flag is the trigger.
  run chezmoi --config "$maven_cfg" --source "$REPO_ROOT" \
    --override-data '{"secrets":{"age":true}}' execute-template -f "$maven"
  [ "$status" -eq 0 ] && [ "$output" = "$maven_personal" ] \
    || fail "an unflagged host with age secrets changed the maven settings: status $status, output: $(printf '%s\n' "$output" | head -5)"

  # Age on and flagged: with no age key decryption cannot succeed, so the
  # deterministic outcome is a failure. The wording of that error is chezmoi's to
  # change, so only the status is asserted — never a silent no-op.
  run chezmoi --config "$maven_cfg" --source "$REPO_ROOT" \
    --override-data '{"host":{"employer_settings":true},"secrets":{"age":true}}' execute-template -f "$maven"
  [ "$status" -ne 0 ] \
    || fail "a flagged host with age secrets rendered no work block and no error: status $status, output: $(printf '%s\n' "$output" | head -5)"
}

@test "a config from before the employer field renders the personal variants" {
  local out="$BATS_TEST_TMPDIR/pre-branch" cfg="$BATS_TEST_TMPDIR/pre-branch-chezmoi.yaml"
  local buildkitd="$REPO_ROOT/home/private_dot_config/exact_docker/exact_buildkitd/symlink_buildkitd.toml.tmpl"
  local sshignore="$REPO_ROOT/home/private_dot_config/exact_private_ssh/exact_config.d/.chezmoiignore.tmpl"
  local goproxy="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/work.sh.tmpl"
  local maven="$REPO_ROOT/home/private_dot_config/exact_maven/settings.xml.tmpl"
  local tmpl override='{"host":{"employer_settings":true},"secrets":{"age":true}}'
  mkdir -p "$out"
  # The pre-branch config shape: .host has no ai_accounts, personal_apps or
  # employer_settings, so a bare field read would fail the render instead of
  # taking the off branch.
  cat >"$cfg" <<EOF
data:
  host:
    arch: "arm64"
    distro:
      family: "darwin"
      id: "darwin"
      layers: ["darwin", "macports"]
    home: "$BATS_TEST_TMPDIR/home"
    source: "$REPO_ROOT/home"
    type: "desktop"
    interactive: true
    restricted: false
    corporate_ca: false
    llm_model: ""
  secrets:
    age: false
EOF

  for tmpl in "$buildkitd" "$sshignore" "$goproxy" "$maven"; do
    chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template -f "$tmpl" >"$out/$(basename "$tmpl")" \
      || fail "$(basename "$tmpl") failed to render without employer_settings"
  done
  grep -Fqx './buildkitd.personal.toml' "$out/symlink_buildkitd.toml.tmpl" \
    || fail "a config without employer_settings must link the personal buildkitd config"
  grep -Fqx 'work.conf' "$out/.chezmoiignore.tmpl" \
    || fail "a config without employer_settings must ignore the employer ssh config"
  ! grep -q . "$out/work.sh.tmpl" || fail "a config without employer_settings exports GOPROXY: $(cat "$out/work.sh.tmpl")"
  python3 - "$out/settings.xml.tmpl" <<'PY'
import sys, xml.etree.ElementTree as ET
want = ["localRepository"]
have = [child.tag.split("}")[-1] for child in ET.parse(sys.argv[1]).getroot()]
assert have == want, have
PY

  # The field is tolerated, not ignored: set, the same config renders the work variants.
  for tmpl in "$buildkitd" "$sshignore" "$goproxy"; do
    chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" execute-template -f "$tmpl" >"$out/$(basename "$tmpl").work"
  done
  grep -Fqx './buildkitd.work.toml' "$out/symlink_buildkitd.toml.tmpl.work" || fail "employer_settings = true lost the work buildkitd config"
  grep -Fqx 'personal.conf' "$out/.chezmoiignore.tmpl.work" || fail "employer_settings = true lost the personal ssh ignore"
  grep -Fqx 'export GOPROXY=direct' "$out/work.sh.tmpl.work" || fail "employer_settings = true lost the GOPROXY export"
  run chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" execute-template -f "$maven"
  [ "$status" -ne 0 ] || [ "$output" != "$(cat "$out/settings.xml.tmpl")" ] \
    || fail "employer_settings = true with age secrets rendered neither the work block nor an error"
}

@test "release quarantine covers mise resolution, npm, and pi package installs and self-update" {
  local out="$BATS_TEST_TMPDIR/quarantine" cooldown
  mkdir -p "$out"
  # The cooldown is data, not a literal: one value feeds mise, npm and pi.
  cooldown="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["supply_chain"]["release_cooldown_days"])' "$REPO_ROOT/home/.chezmoidata/supply-chain.toml")"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_mise/mise.toml.tmpl" "$out/mise.toml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"restricted":false,"source":"/home/testuser/.config/mise/mise.toml","type":"desktop"}}'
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
    assert entry["type"] == "archive", f"{name}: {entry}"
    assert entry["url"] == f"https://github.com/{repo['repo']}/archive/{repo['ref']}.tar.gz", f"{name}: {entry}"
    assert entry["stripComponents"] == 3, f"{name}: {entry}"
    assert entry["include"] == [f"*/skills/{name}/**"], f"{name}: {entry}"
    assert entry["exact"] is True, f"{name}: {entry}"
assert ".config/llama.cpp/qwen-froggeric.jinja" in data
PY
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
  assert_file_exists "$dir/z-defaults.conf"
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
