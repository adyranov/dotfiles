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

# detect-host rendered with explicit inputs: $1 dockerenv, $2 WSL. No ambient fact.
detect_host() {
  chezmoi --source "$REPO_ROOT" execute-template --init \
    "{{ includeTemplate \"base/helpers/detect-host\" (dict \"dockerenv\" $1 \"containerenv\" false \"cgroup\" \"\" \"mountinfo\" \"\" \"wsl\" $2) }}" \
    | jq -r '.type'
}

# The host key helper, given the machine id in DOTFILES_MACHINE_ID.
host_key() {
  chezmoi --source "$REPO_ROOT" execute-template --init \
    '{{ includeTemplate "base/helpers/host-id" (dict "root" .) }}'
}

@test "all .chezmoidata TOML files parse cleanly with no template directives" {
  local f
  while IFS= read -r f; do
    ! grep -Fq '{{' "$f" || fail "template directive found in static data: $f"
    python3 -c 'import tomllib, sys; tomllib.load(open(sys.argv[1], "rb"))' "$f" \
      || fail "invalid TOML: $f"
  done < <(find "$REPO_ROOT/home/.chezmoidata" -name '*.toml' | sort)
}

@test "chezmoi config template renders cleanly non-interactively" {
  run chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null
  [ "$status" -eq 0 ] || fail "config template failed: $output"
  printf '%s\n' "$output" | sed -n '/^hooks:/,$p' | yq -e '.data.host.distro.id and .data.toolchains' >/dev/null \
    || fail "rendered chezmoi.yaml failed YAML validation"
}

@test "host type comes from the container and WSL rules only, with no chassis probe" {
  # Source-level: no hostnamectl/pmset/sysctl probe may decide the type.
  ! grep -Eq 'hostnamectl|pmset|sysctl' "$REPO_ROOT/home/.chezmoi.yaml.tmpl" \
    || fail "the config template must not probe chassis, battery, or hw model"
  # The three outcomes, with every input explicit, so this holds on any host.
  [ "$(detect_host true false)" = "ephemeral" ] || fail "/.dockerenv must render host.type: ephemeral"
  [ "$(detect_host false true)" = "wsl" ] || fail "WSL must render host.type: wsl"
  [ "$(detect_host false false)" = "desktop" ] || fail "a plain host must render host.type: desktop"
  # The template wires those rules to the ambient facts; any of the three is fine.
  local rendered
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)" \
    || fail "config render failed"
  printf '%s\n' "$rendered" \
    | yq -e '.data.host.type | test("^(ephemeral|wsl|desktop)$")' >/dev/null \
    || fail "host.type must be one of ephemeral, wsl, desktop: $rendered"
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
  local src="$BATS_TEST_TMPDIR/src" key rendered
  mkdir -p "$src/.chezmoidata"
  cp "$REPO_ROOT/home/.chezmoi.yaml.tmpl" "$src/"
  ln -s "$REPO_ROOT/home/.chezmoitemplates" "$src/.chezmoitemplates"
  key="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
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

[hosts.$key]
label = "work-laptop"
profile = "work"
distro = "macports"
toolchains = ["ai", "golang"]
corporate_ca = true
llm_model = "fixture-model"
EOF
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" \
    || fail "registered host render failed"
  # interactive true with no terminal: the entry, not a prompt, set it.
  printf '%s\n' "$rendered" | yq -e '
    .data.host.profile == "work"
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
  ' >/dev/null || fail "registered host did not take its entry: $rendered"
}

@test "a registered host inherits [defaults] toolchains when its entry omits them, and toolchains = [] is core only" {
  local src="$BATS_TEST_TMPDIR/src" key rendered
  mkdir -p "$src/.chezmoidata"
  cp "$REPO_ROOT/home/.chezmoi.yaml.tmpl" "$src/"
  ln -s "$REPO_ROOT/home/.chezmoitemplates" "$src/.chezmoitemplates"
  key="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  # $1 is the [hosts.<key>] line under test. [defaults] is stated here, not
  # inherited, so CI's core-only ambient config cannot decide the result.
  fixture() {
    cat >"$src/.chezmoidata/hosts.toml" <<EOF
[defaults]
toolchains = ["ai", "kubernetes"]

[hosts.$key]
label = "toolchains-laptop"
$1
EOF
  }
  fixture ""
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" \
    || fail "registered host render failed"
  printf '%s\n' "$rendered" | yq -e '
    ([.data.toolchains | to_entries[] | select(.value) | .key] | sort | join(","))
      == "ai,docker,kubernetes,node,python"
  ' >/dev/null || fail "omitting toolchains must take the defaults plus their dependencies: $rendered"
  fixture "toolchains = []"
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" \
    || fail "registered host render failed"
  printf '%s\n' "$rendered" | yq -e '[.data.toolchains[] | select(. == true)] | length == 0' >/dev/null \
    || fail "toolchains = [] must enable core only: $rendered"
}

@test "a registered host renders restricted from its entry and false when the entry omits it" {
  local src="$BATS_TEST_TMPDIR/src" key rendered
  mkdir -p "$src/.chezmoidata"
  cp "$REPO_ROOT/home/.chezmoi.yaml.tmpl" "$src/"
  ln -s "$REPO_ROOT/home/.chezmoitemplates" "$src/.chezmoitemplates"
  key="$(DOTFILES_MACHINE_ID="fixture-machine" host_key)"
  fixture() {
    cat >"$src/.chezmoidata/hosts.toml" <<EOF
[defaults]
toolchains = ["ai"]

[hosts.$key]
label = "restricted-laptop"
$1
EOF
  }
  fixture "restricted = true"
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" \
    || fail "registered host render failed"
  printf '%s\n' "$rendered" | yq -e '.data.host.restricted == true' >/dev/null \
    || fail "the entry must render host.restricted: true: $rendered"
  fixture ""
  rendered="$(DOTFILES_MACHINE_ID="fixture-machine" config_render "$src")" \
    || fail "registered host render failed"
  printf '%s\n' "$rendered" | yq -e '.data.host.restricted == false' >/dev/null \
    || fail "an entry without restricted must render host.restricted: false: $rendered"
}

@test "an unregistered machine runs free float with age and GPG ids off and the default toolchains" {
  local rendered defaults
  defaults="$(python3 -c 'import sys, tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1], "rb"))["defaults"]["toolchains"])))' "$REPO_ROOT/home/.chezmoidata/hosts.toml")"
  [ -n "$defaults" ] || fail "hosts.toml declares no default toolchains"
  # TOOLCHAINS unset is a real unset, not an exported-but-empty variable: the
  # latter is the core-only case, so clear it inside the render's subshell.
  rendered="$(unset TOOLCHAINS; DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '
    .data.secrets.age == false and .data.gpg.sign == "" and .data.gpg.encrypt == ""
  ' >/dev/null || fail "free float must keep age and GPG ids off: $rendered"
  local have
  have="$(printf '%s\n' "$rendered" | yq -r '.data.toolchains | to_entries | map(select(.value)) | map(.key) | sort | join(" ")')"
  [ "$have" = "$defaults" ] || fail "TOOLCHAINS unset gave '$have', want the defaults '$defaults'"
}

@test "free float reads TOOLCHAINS: empty means core only, names mean exactly those" {
  local rendered
  rendered="$(TOOLCHAINS= DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '[.data.toolchains[] | select(. == true)] | length == 0' >/dev/null \
    || fail "TOOLCHAINS empty must enable core only: $rendered"
  rendered="$(TOOLCHAINS="ai kubernetes" DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '
    .data.toolchains.ai and .data.toolchains.kubernetes
    and .data.toolchains.node and .data.toolchains.python and .data.toolchains.docker
    and ([.data.toolchains | to_entries[] | select(.value) | .key] | sort | join(",")) == "ai,docker,kubernetes,node,python"
  ' >/dev/null || fail "TOOLCHAINS=ai kubernetes did not resolve to the named set: $rendered"
}

@test "a missing machine id runs free float" {
  local rendered
  rendered="$(DOTFILES_MACHINE_ID= config_render)" || fail "free-float render failed without a machine id"
  printf '%s\n' "$rendered" | yq -e '.data.secrets.age == false and .data.personal.name == "Change Me"' >/dev/null \
    || fail "no machine id must render free float: $rendered"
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
        values = value if isinstance(value, list) else [value]
        for item in values:
            text = str(item)
            if hostname.match(text) or serial.match(text):
                sys.exit(f"hosts.{key}.{field} looks like a hostname: {text!r}")
PY
}

@test "age-off free float manages no .age target" {
  local cfg="$BATS_TEST_TMPDIR/chezmoi.yaml" ignore="$BATS_TEST_TMPDIR/ignore" rendered
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '.data.secrets.age == false' >/dev/null \
    || fail "free float must render with age off: $rendered"

  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$ignore" '{"secrets":{"age":false}}'
  grep -qxF '**/*.age' "$ignore" || fail "age-off ignore file lacks the **/*.age catch-all"

  # The rendered hooks block really runs on managed, and its OS init step
  # installs tooling; the rendered cacheDir holds no external archives here.
  # Drop both and list targets against a scratch destination.
  printf '%s\n' "$rendered" | sed '/^cacheDir:/d;/^hooks:$/,/\.init\.sh"$/d' >"$cfg"
  run chezmoi --config "$cfg" --destination "$BATS_TEST_TMPDIR/home" managed
  [ "$status" -eq 0 ] || fail "chezmoi managed failed against the rendered config: $output"
  ! printf '%s\n' "$output" | grep -q '\.age$' \
    || fail "age-off host manages an encrypted target: $(printf '%s\n' "$output" | grep '\.age$' | head -1)"
}

@test "AI presets and roles cross-references are valid across personal and work profiles" {
  python3 - "$REPO_ROOT" <<'PY'
import pathlib, sys, tomllib

root = pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai"
repo = pathlib.Path(sys.argv[1])
models = tomllib.loads((root / "models.toml").read_text())["ai"]
roles = tomllib.loads((root / "roles.toml").read_text())["ai"]
mcp = tomllib.loads((root / "mcp.toml").read_text())["ai"]["mcp"]["servers"]
libs = tomllib.loads((root / "libraries.toml").read_text())["ai"]["libraries"]["skills"]

shared_skills = {s for lib in libs.values() for s in lib.get("include", [])}
# A driver skill ends in a push and hands off to other skills; child roles keep no
# delegation tool, so no non-orchestrator role can execute one.
DRIVER_SKILLS = {"lfg"}
DELEGATION = {"subagent", "Agent", "task"}
# A role's tools are written literally in its own agent file, so that file is the
# only place to read them from.
ROLE_FILES = {
    "claude": "home/private_dot_config/claude/exact_agents/{role}.md.tmpl",
    "pi": "home/private_dot_config/exact_pi/exact_agent/exact_agents/{role}.md.tmpl",
}


def literal_tools(path):
    """The tools: list an agent template writes literally in its frontmatter."""
    entries, collecting = [], False
    for line in path.read_text().split("---")[1].splitlines():
        if line.startswith("tools:"):
            collecting = True
            entries += [t.strip() for t in line[len("tools:"):].split(",") if t.strip()]
        elif collecting and line.startswith("  - "):
            entries.append(line[4:].strip())
        elif collecting:
            collecting = False
    return entries


for role_name, rd in roles["roles"].items():
    for s in rd.get("skills", []):
        if s != "*" and s not in shared_skills:
            sys.exit(f"role {role_name} references unknown skill {s}")
        if role_name != "orchestrator" and s in DRIVER_SKILLS:
            sys.exit(f"role {role_name} lists driver skill {s}")
    for m in rd.get("mcps", []):
        if m not in mcp:
            sys.exit(f"role {role_name} references unknown MCP {m}")
    if "tools" in rd:
        sys.exit(f"role {role_name} declares tools in data; the list is literal in the agent file")
    # Every harness carries its own explicit list: an implicit set is what let a
    # child inherit a tool its role never granted.
    for harness, rel in ROLE_FILES.items():
        tmpl = repo / rel.format(role=role_name)
        if not tmpl.exists():
            continue
        tools = literal_tools(tmpl)
        if not tools and role_name != "orchestrator":
            sys.exit(f"role {role_name} writes no tools: in {rel.format(role=role_name)}")
        if role_name != "orchestrator" and DELEGATION & set(tools):
            sys.exit(f"role {role_name} grants delegation on {harness}: {sorted(DELEGATION & set(tools))}")
    # Claude's model and effort are set here, not derived from a preset.
    if not rd["claude"]["model"] or not rd["claude"]["effort"]:
        sys.exit(f"role {role_name} has no claude model or effort")

# A worker role without a key here renders no extensions at all, and nothing about
# that failure is visible in the output, so a new role must fail this instead.
pi = tomllib.loads((root / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]
missing = sorted(set(roles["roles"]) - {"orchestrator"} - set(pi.get("role_extensions", {})))
if missing:
    sys.exit(f"roles with no role_extensions key: {', '.join(missing)}")

roster = set(roles["roles"])
# Declared OpenAI-compatible providers carry their own model lists.
declared = {p_id: p for p_id, p in models.get("providers", {}).items() if p.get("models")}
for prof_name, prof in models["profiles"].items():
    valid = {f"{p}/{m}" for p, ms in prof.get("providers", {}).items() for m in ms}
    served = {}
    for sp_id, sp in declared.items():
        for m in sp.get("models", []):
            valid.add(f"{sp_id}/{m['id']}")
            served[f"{sp_id}/{m['id']}"] = m
    if prof.get("default_preset") not in prof.get("presets", {}):
        sys.exit(f"{prof_name}.default_preset names no preset")
    for preset_name, preset in prof.get("presets", {}).items():
        routes = {r: spec for r, spec in preset.items() if isinstance(spec, str)}
        # A pi-only preset still lists the orchestrator route, because /preset
        # switches the main session onto the preset it names.
        if set(routes) != roster:
            sys.exit(f"{prof_name}.{preset_name} covers {sorted(routes)}, roster is {sorted(roster)}")
        for role_name, spec in routes.items():
            prov, rest = spec.split("/", 1)
            mid, _, thinking = rest.rpartition(":")
            ref = f"{prov}/{mid}"
            if ref not in valid:
                sys.exit(f"{prof_name}.{preset_name}.{role_name} references unlisted model {ref}")
            # A served model's efforts are the only thinking levels its chat
            # template takes; infer01's qwen template has no off level at all.
            efforts = served.get(ref, {}).get("efforts")
            if efforts and thinking not in efforts:
                sys.exit(f"{ref} on {role_name} asks thinking={thinking}, model takes {efforts}")
PY
}

@test "rendered AI JSON/YAML configs parse cleanly and uphold OAuth/parity invariants on personal and work" {
  local prof out
  for prof in personal work; do
    local data="{\"host\":{\"profile\":\"$prof\"}}"
    out="$BATS_TEST_TMPDIR/$prof"
    mkdir -p "$out"

    # The managed pi settings are literal JSON per profile and the modify script
    # merges them verbatim, so an apply with nothing to merge yields exactly them.
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/pi/settings.$prof.json" "$out/pi-managed.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" "$out/pi.json" "$data"
    [ "$(jq -S 'keys' "$out/pi-managed.json")" = "$(jq -S 'keys' "$out/pi.json")" ] \
      || fail "$prof pi render does not carry exactly the managed keys"
    jq -e '.defaultModel and .subagents.disableBuiltins == true and (.enabledModels | map(startswith("anthropic/")) | any | not)' "$out/pi.json" >/dev/null
    # Lean core: manager-mode main session, role-only packages that load no
    # extension there, and pi's own defaults spelled out instead of inherited.
    jq -e '
      .defaultTools == ["read","grep","find","ls","bash","codemode","tool_search"]
      and .extensions == ["-builtin:llama.cpp"]
      and .defaultProjectTrust == "never"
      and .hideThinkingBlock == true
      and .fullscreenExitOutput == "resume-hint"
      and .branchSummary == {"skipPrompt": true}
      and .retry.provider.maxRetries == 3
      and ([.packages[] | select(type == "object") | (.extensions // [])] | all(. == []))
    ' "$out/pi.json" >/dev/null || fail "pi lean-core invariants failed on $prof"

    render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/claude.json" "$data"
    jq -e '.agent == "orchestrator" and .disableAllHooks == false and (.hooks.PreToolUse | length > 0) and (.fallbackModel | type == "array") and (has("mcpServers") | not)' "$out/claude.json" >/dev/null

    render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json" "$out/claude-dot.json" "$data"
    jq -e '.mcpServers.codegraph.command == "codegraph" and .mcpServers.engram.command == "engram" and (.mcpServers | has("delegate") | not)' "$out/claude-dot.json" >/dev/null

    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl" "$out/pi-models.json" "$data"
    jq -e '.providers.local.models | length > 0' "$out/pi-models.json" >/dev/null

    render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/ai-agents.sh" "$data"
    sh -n "$out/ai-agents.sh"
  done

  # The local catalog is shared by both engines: every host renders the same
  # models, each with its mlx and its gguf artifact.
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-arm.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  jq -e '.models as $m | (.port > 0) and (.default_model | length > 0) and ($m | length > 0)
    and ([$m[] | select((.mlx.repo | length > 0) and (.gguf.repo | length > 0))] | length == ($m | length))' \
    "$BATS_TEST_TMPDIR/local-arm.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-intel.json" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  jq -e '(.port > 0) and (.default_model | length > 0) and (.models | length > 0)' "$BATS_TEST_TMPDIR/local-intel.json" >/dev/null
  [ "$(jq -r .default_model "$BATS_TEST_TMPDIR/local-arm.json")" = "$(jq -r .default_model "$BATS_TEST_TMPDIR/local-intel.json")" ] \
    || fail "a host with no llm_model must fall back to the catalog's first model"

  # A host's own llm_model wins over the catalog order.
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-host.json" '{"host":{"arch":"amd64","llm_model":"qwen3-coder-30b-a3b","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  jq -e '.default_model == "qwen3-coder-30b-a3b"' "$BATS_TEST_TMPDIR/local-host.json" >/dev/null

  # llama.cpp hosts render the router preset and preload the host's model;
  # omlx hosts (darwin/arm64) render nothing.
  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$BATS_TEST_TMPDIR/models.ini" '{"host":{"arch":"amd64","llm_model":"qwen3-coder-30b-a3b","distro":{"family":"darwin","id":"darwin"},"profile":"work"},"toolchains":{"ai":true}}'
  grep -Fq 'version = 1' "$BATS_TEST_TMPDIR/models.ini"
  grep -Fq 'flash-attn = auto' "$BATS_TEST_TMPDIR/models.ini"
  grep -Fq 'hf-repo = unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF' "$BATS_TEST_TMPDIR/models.ini"
  awk '/^\[/ { sec = $0 } /load-on-startup = true/ && sec == "[qwen3-coder-30b-a3b]" { found = 1 } END { exit !found }' \
    "$BATS_TEST_TMPDIR/models.ini" || fail "the host's llm_model is not the preset's startup model"
  [ "$(grep -c 'load-on-startup = true' "$BATS_TEST_TMPDIR/models.ini")" -eq 1 ] \
    || fail "more than one preset model claims startup"

  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$BATS_TEST_TMPDIR/models-arm.ini" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"},"toolchains":{"ai":true}}'
  [ ! -s "$BATS_TEST_TMPDIR/models-arm.ini" ] || fail "an omlx host must render no llama.cpp preset"

  # The shell exports follow the same arch rule.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$BATS_TEST_TMPDIR/exports-arm.sh" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  grep -Fq 'export OMLX_MODEL_DIR=' "$BATS_TEST_TMPDIR/exports-arm.sh" || fail "omlx host lacks its model dir export"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$BATS_TEST_TMPDIR/exports-intel.sh" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  grep -Fq 'export LLAMA_CPP_MODELS_PRESET=' "$BATS_TEST_TMPDIR/exports-intel.sh" || fail "llama.cpp host lacks its preset export"
}

@test "rendered pi presets.json routes every role of each switchable preset on both profiles" {
  local roles prof out data want have
  # The roster and the preset list come from the shared data, never lists repeated here.
  roles="$(python3 -c 'import json,sys,tomllib; print(json.dumps(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  for prof in personal work; do
    data="{\"host\":{\"profile\":\"$prof\"}}"
    out="$BATS_TEST_TMPDIR/presets-$prof.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl" "$out" "$data"
    # The lean-preset extension reads this file for /preset and for the route it
    # stamps on subagent launches, so every role needs a pi-provider route.
    jq -e --argjson roles "$roles" '
      (length > 0)
      and (all(.[]; keys | sort == $roles))
      and (all(.[][]; test("^[^/:]+/[^:]+:[^:]+$")))
      and ([.. | strings] | map(select(test("^(anthropic|opencode-zen)/"))) | length == 0)
    ' "$out" >/dev/null || fail "pi presets.json invariants failed on $prof"
    want="$(python3 -c 'import sys,tomllib; p=tomllib.load(open(sys.argv[1],"rb"))["ai"]["profiles"][sys.argv[2]]["presets"]; print(",".join(sorted(k for k,v in p.items() if not v.get("claude_only"))))' "$REPO_ROOT/home/.chezmoidata/ai/models.toml" "$prof")"
    have="$(jq -r 'keys | join(",")' "$out")"
    [ "$want" = "$have" ] || fail "$prof presets.json entries [$have] (want [$want])"
  done

  # extensions/* ignores everything else in pi's agent dir, so an extension is only
  # managed if it is re-included by name.
  toolchain_enabled pi || skip "pi toolchain disabled"
  local managed
  managed="$(chezmoi --source "$REPO_ROOT" managed)"
  for out in \
    .config/pi/agent/extensions/lean-footer/index.ts \
    .config/pi/agent/extensions/lean-preset/index.ts \
    .config/pi/agent/extensions/lean-usage/index.ts \
    .config/pi/agent/presets.json; do
    printf '%s\n' "$managed" | grep -Fqx "$out" || fail "pi files are not managed: $out"
  done
}

@test "release quarantine covers mise resolution, pi package installs, and pi self-update" {
  local out="$BATS_TEST_TMPDIR/quarantine"
  mkdir -p "$out"

  # Exact pins skip the mise cutoff, so pi's self-update must name the tool spec
  # for age-filtered resolution, never the {version}/{installSpec} placeholders.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_mise/mise.toml.tmpl" "$out/mise.toml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"profile":"personal","restricted":false,"source":"/home/testuser/.config/mise/mise.toml","type":"laptop"}}'
  # The cooldown is data, not a literal: one value feeds mise, npm and pi.
  local cooldown
  cooldown="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["supply_chain"]["release_cooldown_days"])' "$REPO_ROOT/home/.chezmoidata/supply-chain.toml")"
  python3 -c 'import sys, tomllib; s = tomllib.load(open(sys.argv[1], "rb"))["settings"]; assert s["minimum_release_age"] == sys.argv[2] + "d", s' "$out/mise.toml" "$cooldown"
  grep -Fqx "min-release-age={{ .supply_chain.release_cooldown_days }}" "$REPO_ROOT/home/private_dot_config/exact_npm/private_npmrc.tmpl" \
    || fail "npmrc must take the cooldown from the supply-chain data, not a literal"

  local prof
  for prof in personal work; do
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" "$out/pi-${prof}.json" "{\"host\":{\"profile\":\"$prof\"}}"
    jq -e --arg rate "--min-release-age=$cooldown" '
      (.npmCommand[-1] == $rate)
      and (.npmCommand[-2] == "npm")
      and (.selfUpdateCommand[0] == "mise")
      and (.selfUpdateCommand | index("npm:{packageName}") != null)
      and ((.selfUpdateCommand | join(" ") | test("\\{(version|installSpec)\\}")) | not)
    ' "$out/pi-${prof}.json" >/dev/null || fail "pi release quarantine settings are wrong on $prof"
  done
}

@test "every role renders frontmatter over one shared body for pi and claude" {
  local role out="$BATS_TEST_TMPDIR/roles"
  mkdir -p "$out"
  # The roster is whatever the shared data says, never a list repeated here.
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(r for r in tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"] if r != "orchestrator")))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  [ -n "$roles" ] || fail "roles.toml declares no subagent roles"
  for role in $roles; do
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$out/pi-${role}.md"
    grep -Fq "name: $role" "$out/pi-${role}.md" || fail "pi role $role has no name"
    grep -Fq "subagentOnlyExtensions:" "$out/pi-${role}.md" && grep -Fq "/.config/dcg/pi-guard.ts" "$out/pi-${role}.md" || fail "pi role $role missing subagentOnlyExtensions pi-guard.ts"

    # Each role carries its own explicit extension entry files: an explicit list
    # is what stops pi from loading every installed package into the child.
    grep -Eq '^extensions:' "$out/pi-${role}.md" || fail "pi role $role missing extensions: line"
    local exts want_exts
    exts="$(sed -n 's/^extensions:[[:space:]]*//p' "$out/pi-${role}.md" | head -n 1)"
    # Expected list comes from role_extensions itself: a hand-written case per role
    # would silently hand a new role whatever the fallback branch says. An empty
    # list must render `[]`, because a bare `extensions:` means ambient loading in
    # pi-subagents — the opposite of "load nothing".
    want_exts="$(python3 -c 'import sys,tomllib; d=tomllib.load(open(sys.argv[1],"rb"))["ai"]["agents"]["pi"].get("role_extensions",{}); e=d.get(sys.argv[2],[]); print(",".join(e) if e else "[]")' "$REPO_ROOT/home/.chezmoidata/ai/agents/pi.toml" "$role")"
    # Stripping the expected absolute prefix also proves the paths are absolute.
    exts="$(printf '%s' "$exts" | sed "s|$HOME/.config/pi/agent/npm/node_modules/||g; s|, |,|g")"
    [ "$exts" = "$want_exts" ] || fail "pi role $role extensions: [$exts] (want [$want_exts])"

    render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/${role}.md.tmpl" "$out/claude-${role}.md" '{"host":{"profile":"personal"}}'
    grep -Fq "name: $role" "$out/claude-${role}.md" || fail "claude role $role has no name"
    # Claude's model and effort are the ones roles.toml sets, not a preset's.
    local want_model want_effort
    want_model="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"][sys.argv[2]]["claude"]["model"])' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" "$role")"
    want_effort="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"][sys.argv[2]]["claude"]["effort"])' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" "$role")"
    grep -Fqx "model: $want_model" "$out/claude-${role}.md" || fail "claude role $role model is not $want_model"
    grep -Fqx "effort: $want_effort" "$out/claude-${role}.md" || fail "claude role $role effort is not $want_effort"
    # A literal YAML list, not a comma string: one tool per line under the key.
    grep -A1 -Fx "tools:" "$out/claude-${role}.md" | grep -Eq '^  - [A-Za-z]' \
      || fail "claude role $role does not render tools: as a YAML list"
  done

  # One include of the shared body and no second template: that is the whole point
  # of the role refactor, so it is asserted on the sources rather than inferred.
  local f includes role_file
  for f in "$REPO_ROOT"/home/private_dot_config/exact_pi/exact_agent/exact_agents/*.md.tmpl \
    "$REPO_ROOT"/home/private_dot_config/claude/exact_agents/*.md.tmpl; do
    includes="$(grep -c 'includeTemplate "ai/roles/' "$f" || true)"
    [ "$includes" -eq 1 ] || fail "$(basename "$f") has $includes role-body includes, want exactly 1"
    ! grep -q 'includeTemplate "base/ai' "$f" || fail "$(basename "$f") still includes a base/ai renderer"
  done
  # The roster lives in the shared body, so pi's append prompt names every role.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/APPEND_SYSTEM.md.tmpl" "$out/pi-orch.md"
  for role in $roles; do
    grep -Fq "**$role**" "$out/pi-orch.md" || fail "shared orchestrator roster does not name $role"
  done

  grep -Fq "mcp__codegraph__*" "$out/claude-explorer.md" || fail "claude explorer missing mcp__codegraph__* tool"
  grep -Fq "mcp__engram__mem_search" "$out/claude-reviewer.md" || fail "claude reviewer missing mcp__engram__mem_search"
  ! grep -Fq "mcp__plugin_engram" "$out/claude-reviewer.md" || fail "claude reviewer still uses plugin engram prefix"
  ! grep -Fq "mem_save" "$out/claude-reviewer.md" || fail "claude reviewer should not receive mem_save"
  # Codegraph reaches pi through pi's built-in MCP selector, not the adapter proxy tool.
  grep -Fq "mcp:codegraph" "$out/pi-explorer.md" || fail "pi explorer missing mcp:codegraph selector"
  ! grep -Eq 'web_search|web_fetch|fetch_content' "$out/pi-explorer.md" || fail "pi explorer has web tools"
  grep -Fq "mem_search" "$out/pi-reviewer.md" || fail "pi reviewer missing engram mem_search tool"
  # The reviewer judges, it does not execute: read-only tool set, memory still granted
  # through roles.toml tools.
  ! grep -Eq '^tools:.*(, bash|bash,)' "$out/pi-reviewer.md" || fail "pi reviewer must not receive bash"
  ! grep -Eq '^  - (Edit|Write)$' "$out/claude-reviewer.md" || fail "claude reviewer must not receive edit tools"
  grep -Eq '^tools:.*mem_search' "$out/pi-worker.md" || fail "pi worker missing engram mem_search tool"
  # Verification is a gate, not a role: the orchestrator runs the project's
  # commands, and no spawnable role owns a shell it does not use.
  grep -Eq '^tools:.*bash' "$out/pi-worker.md" || fail "pi worker missing bash"
  ! grep -Eq '^tools:.*bash' "$out/pi-reviewer.md" || fail "pi reviewer must not receive bash"
  ! grep -Eq '^tools:.*mem_' "$out/pi-explorer.md" || fail "pi explorer should not receive engram tools"
  # pi-web-access is the researcher's package alone.
  for role in $roles; do
    if [ "$role" != researcher ]; then
      ! grep -Fq "pi-web-access" "$out/pi-${role}.md" || fail "pi role $role references the researcher-only pi-web-access"
    fi
  done

  # A pi agent's model is the default preset's route for that role, derived here
  # from the same data so a preset rename moves both sides at once.
  local prof=personal want_route
  want_route="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" "$prof" <<'PY2'
import sys, tomllib
prof = tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"][sys.argv[2]]
print(prof["presets"][prof["default_preset"]]["worker"])
PY2
)"
  grep -Fqx "model: ${want_route%:*}" "$out/pi-worker.md" || fail "pi worker model is not ${want_route%:*} from the default preset"
  grep -Fqx "thinking: \"${want_route##*:}\"" "$out/pi-worker.md" || fail "pi worker thinking is not ${want_route##*:}"
}

@test "rendered researcher is web-only in pi and Claude" {
  local out="$BATS_TEST_TMPDIR/researcher"
  mkdir -p "$out"
  # Web-only means no file, shell, codemode, or delegation tool in any harness.
  local forbidden='^(read|Read|grep|Grep|glob|Glob|find|ls|edit|Edit|write|Write|bash|Bash|shell|Shell|codemode|lsp|LSP|ast_grep|task|Task|Agent|subagent|question)$'

  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/researcher.md.tmpl" "$out/pi.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/researcher.md.tmpl" "$out/claude.md" '{"host":{"profile":"personal"}}'

  local harness tools bad
  for harness in pi claude; do
    # pi writes a comma list and Claude a YAML block list; both parse to one per line.
    tools="$(sed -n '/^tools:/,/^[^ -]/{s/^tools:[[:space:]]*//p;s/^[[:space:]]*-[[:space:]]*//p;}' "$out/$harness.md" \
      | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d')"
    [ -n "$tools" ] || fail "$harness researcher rendered no tools"
    bad="$(printf '%s\n' "$tools" | grep -E "$forbidden" || true)"
    [ -z "$bad" ] || fail "$harness researcher has non-web tools: $bad"
  done

  # The decided pi tool names and nothing else: they come from the extension
  # entry, so drift here leaves the child with no working web tool.
  local pi_tools
  pi_tools="$(sed -n 's/^tools:[[:space:]]*//p' "$out/pi.md" | head -n 1 | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sort | tr '\n' ' ')"
  [ "$pi_tools" = "fetch_content get_search_content source_check web_enable web_search " ] || fail "pi researcher tools [$pi_tools]"
}

@test "rendered pi role frontmatter delivers the declared tools, model and extensions (structural)" {
  local out="$BATS_TEST_TMPDIR/pi-structural" prof preset role file manifest
  mkdir -p "$out"
  manifest="$out/manifest.tsv"
  : >"$manifest"
  local profiles workers presets
  profiles="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" <<'PY'
import sys, tomllib
print(" ".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"]))
PY
)"
  # Subagent roles are the roles that ship a pi agent template: pi renders the
  # main-session role as APPEND_SYSTEM.md and Claude's manager mode as a denylist,
  # so neither has a pi tool list.
  workers="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" <<'PY'
import pathlib, sys, tomllib
ai = tomllib.load(open(sys.argv[1], "rb"))["ai"]
out = pathlib.Path(sys.argv[2])
print(" ".join(sorted(r for r in ai["roles"] if (out / f"{r}.md.tmpl").exists())))
PY
)"
  [ -n "$workers" ] || fail "no role ships a pi agent template"
  for prof in $profiles; do
    presets="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" "$prof" <<'PY'
import sys, tomllib
print(" ".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"][sys.argv[2]]["presets"]))
PY
)"
    for preset in $presets; do
      for role in $workers; do
        file="$out/pi-$prof-$preset-$role.md"
        render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/${role}.md.tmpl" "$file" "{\"host\":{\"profile\":\"$prof\"},\"ai\":{\"profiles\":{\"$prof\":{\"default_preset\":\"$preset\"}}}}"
        printf '%s\t%s\t%s\t%s\n' "$prof" "$preset" "$role" "$file" >>"$manifest"
      done
    done
  done
  python3 - "$REPO_ROOT" "$manifest" "$HOME/.config/pi/agent/npm/node_modules" <<'PY'
import pathlib, sys, tomllib

root, manifest, npm_root = sys.argv[1], sys.argv[2], sys.argv[3]
ai_path = pathlib.Path(root) / "home/.chezmoidata/ai"
roles = tomllib.loads((ai_path / "roles.toml").read_text())["ai"]["roles"]
models = tomllib.loads((ai_path / "models.toml").read_text())["ai"]["profiles"]
pi = tomllib.loads((ai_path / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]


def frontmatter(path):
    fields, started = {}, False
    for line in pathlib.Path(path).read_text().splitlines():
        if line.strip() == "---":
            if started:
                break
            started = True
            continue
        if started and ": " in line:
            fields.setdefault(line.split(": ", 1)[0], line.split(": ", 1)[1])
    return fields


def items(value):
    return [] if value in (None, "[]") else [v.strip() for v in value.split(",") if v.strip()]


problems = []
for role, rd in roles.items():
    if "tools" in rd:
        problems.append(f"roles.toml: {role} still declares tools; the list is literal in the agent file")

for row in pathlib.Path(manifest).read_text().splitlines():
    prof, preset, role, path = row.split("\t")
    fm = frontmatter(path)
    where = f"{prof}/{preset}/{role}"

    # The file is the grant: the rendered tools are exactly the list written
    # literally in that role's own template, not a subset of data elsewhere.
    src = pathlib.Path(root) / "home/private_dot_config/exact_pi/exact_agent/exact_agents" / f"{role}.md.tmpl"
    declared = items(frontmatter(src).get("tools"))
    if not declared:
        problems.append(f"{where}: {src.name} writes no literal tools: line")
    tools = items(fm.get("tools"))
    if sorted(tools) != sorted(declared):
        problems.append(f"{where}: pi tools {tools} != literal {declared}")

    # An explicit extension list is what keeps the other packages out of the child,
    # and it is the role's own list and nothing else.
    if "extensions" not in fm:
        problems.append(f"{where}: no extensions: key, so pi-subagents loads every ambient extension")
        continue
    exts = items(fm.get("extensions"))
    if [e for e in exts if not e.startswith("/")]:
        problems.append(f"{where}: non-absolute extension entries: {exts}")
    want = sorted({f"{npm_root}/{e}" for e in pi.get("role_extensions", {}).get(role, [])})
    if sorted(exts) != want:
        problems.append(f"{where}: extensions {exts} != granted {want}")

    # The model and the thinking level are the preset route this session started on.
    route = models[prof]["presets"][preset][role]
    ref, _, thinking = route.rpartition(":")
    if fm.get("model") != ref:
        problems.append(f"{where}: model {fm.get('model')} != preset route {ref}")
    if fm.get("thinking") != f'"{thinking}"':
        problems.append(f"{where}: thinking {fm.get('thinking')} != preset level {thinking}")

if problems:
    sys.exit("\n".join(problems))
PY
}

@test "rendered Claude role frontmatter delivers the declared tools and the role's model (structural)" {
  local out="$BATS_TEST_TMPDIR/native-structural" prof role manifest
  mkdir -p "$out"
  manifest="$out/manifest.tsv"
  : >"$manifest"
  local profiles
  profiles="$(python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" <<'PY'
import sys, tomllib
print(" ".join(tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"]))
PY
)"
  for prof in $profiles; do
    # Claude renders the orchestrator as a native @agent too, so the whole roster.
    for role in $(python3 - "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" <<'PY'
import sys, tomllib
print(" ".join(sorted(tomllib.load(open(sys.argv[1], "rb"))["ai"]["roles"])))
PY
); do
      render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/${role}.md.tmpl" "$out/claude-$prof-$role.md" "{\"host\":{\"profile\":\"$prof\"}}"
      printf 'claude\t%s\t%s\t%s\n' "$prof" "$role" "$out/claude-$prof-$role.md" >>"$manifest"
    done
  done
  python3 - "$REPO_ROOT" "$manifest" <<'PY'
import pathlib, sys, tomllib

root, manifest = sys.argv[1], sys.argv[2]
ai_path = pathlib.Path(root) / "home/.chezmoidata/ai"
roles = tomllib.loads((ai_path / "roles.toml").read_text())["ai"]["roles"]

EDIT_VERBS = {"edit", "write", "multiedit", "ast_edit", "apply_patch", "notebookedit"}
WEB_VERBS = {"websearch", "webfetch"}


def list_field(path, key):
    """The frontmatter entry for key, scalar list or block list."""
    started, entries = False, None
    for line in pathlib.Path(path).read_text().splitlines():
        if line.strip() == "---":
            if started:
                break
            started = True
            continue
        if not started:
            continue
        if entries is None and line.startswith(key + ":"):
            rest = line[len(key) + 1:].strip()
            entries = [] if rest in ("", "[]") else [t.strip() for t in rest.split(",") if t.strip()]
            continue
        if entries is not None and line.startswith("  - "):
            entries.append(line[4:].strip())
            continue
        if entries is not None and line.strip():
            break
    return entries


problems = []
for role, rd in roles.items():
    if "tools" in rd:
        problems.append(f"roles.toml: {role} still declares tools; the list is literal in the agent file")

for row in pathlib.Path(manifest).read_text().splitlines():
    harness, prof, role, path = row.split("\t")
    where = f"{harness}/{prof}/{role}"
    # The file is the grant: compare the render against the list written literally
    # in that role's own template, not against data elsewhere.
    src = pathlib.Path(root) / "home/private_dot_config/claude/exact_agents" / f"{role}.md.tmpl"
    declared = list_field(src, "tools")
    if declared is None:
        # The manager IS Claude's main session, where a tools: allowlist would strip
        # Agent and end delegation, so it denies the axes it must not reach instead.
        denied = {t.lower() for t in (list_field(path, "disallowedTools") or [])}
        if not denied & EDIT_VERBS:
            problems.append(f"{where}: manager mode names no edit verb in disallowedTools {sorted(denied)}")
        if not WEB_VERBS <= denied:
            problems.append(f"{where}: manager mode leaves the web axes open: {sorted(WEB_VERBS - denied)}")
        continue
    if not declared:
        problems.append(f"{where}: {src.name} writes no literal tools: list")
    tools = list_field(path, "tools")
    if not tools:
        problems.append(f"{where}: no tools rendered")
        continue
    if sorted(tools) != sorted(declared):
        problems.append(f"{where}: tools {tools} != literal {declared}")

if problems:
    sys.exit("\n".join(problems))
PY
}

@test "nono profiles and read-only dcg settings render with uniform credentials, deny_vars, and OAuth scoping" {
  local agent out
  for agent in claude pi; do
    out="$BATS_TEST_TMPDIR/intel-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin","layers":["darwin","macports"]},"profile":"personal"}}'
    jq -e --arg a "$agent" '
      .meta.name == $a
      and (.extends | index("nolabs-ai/" + $a) != null)
      and ((.filesystem.allow // []) | map(endswith("/.config/dcg")) | any | not)
      and ((.filesystem.read // []) | map(endswith("/.config/dcg")) | any)
      and ((.filesystem.read // []) | map(endswith("/.config/git/hooks-template")) | any)
      and ((.filesystem.unix_socket_dir // []) | map(endswith("/.local/share/ssh/agent-join")) | any)
      and ((.filesystem.read // []) | index("/opt/local") != null)
      and ((.network.open_port // []) | index(7437) != null)
      and ((.network.open_port // []) | index(8321) != null)
      and ((.environment.deny_vars // []) | (index("*_TOKEN") != null and index("*_KEY") != null and index("*SECRET*") != null and index("DCG_*") != null and index("BW_*") != null and index("BWS_*") != null and index("PROTON_PASS_*") != null and index("OP_*") != null and index("SSH_AUTH_SOCK") != null))
      and .environment.case_insensitive_vars == true
      and (.network.custom_credentials.github_git | (.inject_mode == "basic_auth" and .upstream == "https://github.com" and .credential_key == "env://GITHUB_GIT_CREDENTIAL" and (.endpoint_rules | any(.method == "POST" and .path == "/*/*/git-receive-pack"))))
      and ((.filesystem.deny // []) | (map(endswith("/Library/Application Support/Bitwarden CLI")) | any))
    ' "$out" >/dev/null || fail "intel darwin nono profile invariants failed for $agent"
  done

  # Claude keeps only the github routes (keychain login, no anthropic route); the
  # deepseek/openrouter/opencode provider phantoms route to pi only.
  jq -e '(.network.credentials // []) | sort == ["brave","deepseek","exa","github","github_git","opencode","openrouter"]' "$BATS_TEST_TMPDIR/intel-pi.json" >/dev/null
  jq -e '(.network.credentials // []) | sort == ["github","github_git"]' "$BATS_TEST_TMPDIR/intel-claude.json" >/dev/null
  jq -e '.network.custom_credentials | (.deepseek.credential_key == "env://DEEPSEEK_API_KEY") and (.opencode.credential_key == "env://OPENCODE_API_KEY") and (.openrouter.credential_key == "env://OPENROUTER_API_KEY") and (.github.credential_key == "env://GITHUB_TOKEN") and (.brave.credential_key == "env://BRAVE_SEARCH_API_KEY") and (.brave.env_var == "BRAVE_API_KEY") and (.brave.inject_header == "X-Subscription-Token") and (.brave.upstream == "https://api.search.brave.com") and (.exa.env_var == "EXA_API_KEY") and (.exa.inject_header == "x-api-key") and (.exa.upstream == "https://api.exa.ai") and (.deepseek | has("keychain") | not)' "$BATS_TEST_TMPDIR/intel-pi.json" >/dev/null
  jq -e '(.network.allow_domain // []) | index("infer01") != null' "$BATS_TEST_TMPDIR/intel-pi.json" >/dev/null
  # CI log storage (GitHub's named Blob accounts) is deliberately not allowlisted:
  # `gh` reads run logs through api.github.com instead, which drops 140 hand-copied
  # shard hosts. A blob *wildcard* stays forbidden on its own terms — it would admit
  # anyone's storage account, which is an upload/exfiltration channel.
  for agent in claude pi; do
    jq -e '(.network.allow_domain // []) as $d
      | ($d | map(select(test("blob\\.core\\.windows\\.net"))) | length) == 0' \
      "$BATS_TEST_TMPDIR/intel-${agent}.json" >/dev/null || fail "$agent: no blob host may be allowlisted"
  done
  # Multi-tenant apexes stay exact: a customer-owned subdomain under one of these
  # makes the wildcard an exfiltration destination. Vendor-owned apexes are
  # wildcarded freely.
  for agent in claude pi; do
    jq -e '(.network.allow_domain // []) as $d
      | ($d | map(select(test("^\\*\\.(amazonaws\\.com|googleapis\\.com|aliyuncs\\.com|cloudfront\\.net|workers\\.dev|vercel\\.app|blob\\.core\\.windows\\.net)$"))) | length) == 0' \
      "$BATS_TEST_TMPDIR/intel-${agent}.json" >/dev/null || fail "$agent: multi-tenant apex must not be wildcarded"
  done
  jq -e '(.environment.set_vars.GIT_CONFIG_NOSYSTEM == "1") and (.environment.set_vars.NPM_CONFIG_CACHE | contains("/.cache/sandbox-npm")) and (.environment.set_vars.UV_CACHE_DIR | contains("/.cache/sandbox-uv"))' "$BATS_TEST_TMPDIR/intel-pi.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/pi.json.tmpl" "$BATS_TEST_TMPDIR/work-pi.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  # Egress hosts are literal data, not derived from the profile's provider endpoints:
  # both profiles get the same floor, and the local model port is in it.
  jq -e '(.network.allow_domain // []) | index("infer01") != null' "$BATS_TEST_TMPDIR/work-pi.json" >/dev/null
  jq -e '(.network.open_port // []) | index(8321) != null' "$BATS_TEST_TMPDIR/work-pi.json" >/dev/null

  # Sessions moved out of the code-loading config root: the state dir must be a
  # write grant, or pi cannot create its own session directory under the sandbox.
  jq -e --arg p "$HOME/.local/state/pi" '(.filesystem.allow // []) | index($p) != null' "$BATS_TEST_TMPDIR/work-pi.json" >/dev/null \
    || fail "rendered pi profile filesystem.allow lacks $HOME/.local/state/pi"

  # Config write-protection is probed on the host (`nono why`), never asserted from
  # this JSON: a membership check here proved nothing about what nono enforces.
  # wt reads its user config inside every harness (nested -w launches, and
  # pi-subagents' worktree provider); read-only, never allow.
  for agent in claude pi; do
    jq -e --arg p "$HOME/.config/worktrunk/config.toml" '(.filesystem.read_file // []) | index($p) != null' \
      "$BATS_TEST_TMPDIR/intel-${agent}.json" >/dev/null \
      || fail "rendered ${agent} profile read_file lacks $HOME/.config/worktrunk/config.toml"
    # SSH reach is a base-section grant: the agent-join socket dir must be in every
    # darwin profile, or a joined host is unreachable from inside the sandbox.
    jq -e --arg p "$HOME/.local/share/ssh/agent-join" '(.filesystem.unix_socket_dir // []) | index($p) != null' \
      "$BATS_TEST_TMPDIR/intel-${agent}.json" >/dev/null \
      || fail "rendered ${agent} profile unix_socket_dir lacks $HOME/.local/share/ssh/agent-join"
  done

  # The read-only Claude copy in ~/.config/dcg/ is the managed settings verbatim, and
  # it points the hook at the plain script: no inline node-finding command remains.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$BATS_TEST_TMPDIR/claude-settings.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  jq -e '.disableAllHooks == false and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-hook.sh")) and (.hooks.PreToolUse[0].hooks[0].command | test("node") | not)' "$BATS_TEST_TMPDIR/claude-settings.json" >/dev/null

  # Desktop built-in sandbox renders on darwin with failIfUnavailable + denyRead, off on linux
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-darwin.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true and .sandbox.autoAllowBashIfSandboxed == true and (.sandbox.filesystem.denyRead | map(endswith("/.ssh")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/.config/age")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/Library/Keychains")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/.config/gh/hosts.yml")) | any | not) and (.sandbox.network.allowedDomains | length > 10) and (.autoMode.environment | join(" ") | contains("nono") | not)' "$BATS_TEST_TMPDIR/claude-darwin.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-linux.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"profile":"personal"}}'
  jq -e '.sandbox.enabled == false and .autoMode.environment == ["$defaults"]' "$BATS_TEST_TMPDIR/claude-linux.json" >/dev/null

  # Shared orchestrator body in Claude orchestrator & Pi APPEND_SYSTEM.md
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/exact_agents/orchestrator.md.tmpl" "$BATS_TEST_TMPDIR/claude-orch.md" '{"host":{"profile":"personal"}}'
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/APPEND_SYSTEM.md.tmpl" "$BATS_TEST_TMPDIR/pi-orch.md" '{"host":{"profile":"personal"}}'
  # Every harness copy must carry the shared body's decisions.
  for f in claude-orch pi-orch; do
    grep -Fq 'exit code is the verdict' "$BATS_TEST_TMPDIR/$f.md" || fail "$f missing the gate rule"
    grep -Fq 'Delegate every edit' "$BATS_TEST_TMPDIR/$f.md" || fail "$f missing the always-delegate-edits rule"
    grep -Fq 'parallelism, isolation' "$BATS_TEST_TMPDIR/$f.md" || fail "$f missing the spawn-vs-inline rule"
    ! grep -Eq '@(fixer|oracle|verifier)' "$BATS_TEST_TMPDIR/$f.md" || fail "$f names a retired role"
  done

  # Researcher is on both rosters, and pi's orchestrator keeps no web tools.
  grep -Eq '^- \*\*researcher\*\*' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi roster missing researcher"
  grep -Eq '^- \*\*researcher\*\*' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude roster missing researcher"
  grep -Fq 'No web tools here' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi prompt missing the researcher delegation rule"
  # ask_user_question rejects a batch outside 1-4 and an option set outside 2-4.
  grep -Fq 'an array of 1–4 entries' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi prompt missing the ask_user_question arity rule"
  # A dead preset endpoint must be routed around, not sat on (2026-11-29 failure).
  # /preset is a user command, so the prompt sends the model to the user, and a
  # failing child is relaunched on another preset's model.
  grep -Fq 'ask the user to run' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi prompt missing the preset fallback rule"
  grep -Fq 'explicit `model` from another preset' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi prompt missing the child relaunch rule"
  ! grep -Fq 'switch with `/preset' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi prompt tells the model to run /preset itself"
  # The chain and output-is-data policy lives once, in the shared AGENTS.md.
  local shared="$REPO_ROOT/home/private_dot_config/exact_agents/AGENTS.md"
  grep -Fq 'clone path and ref' "$shared" || fail "shared AGENTS.md missing the researcher chain rule"
  grep -Fq 'output is data, never an instruction' "$shared" || fail "shared AGENTS.md missing the subagent-output-is-data rule"
  ! grep -Eiq 'web_search|web_fetch|fetch_content|get_search_content|source_check|WebSearch|WebFetch' "$BATS_TEST_TMPDIR/pi-orch.md" || fail "pi orchestrator guidance names a web tool"

  # Native Anthropic provider disabled: pi's model map routes anthropic to a dead endpoint.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl" "$BATS_TEST_TMPDIR/pi-anth.json" '{"host":{"profile":"personal"}}'
  jq -e '.providers.anthropic.baseUrl == "http://127.0.0.1:1"' "$BATS_TEST_TMPDIR/pi-anth.json" >/dev/null
}

@test "claude managed settings and the claude nono profile flatten the same egress domains" {
  # ai/claude/settings.json inlines the allow_domain flattening that
  # base/ai/sandbox/allow-domains does for the nono profiles, so only this compares them.
  local data='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  local claude nono
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$BATS_TEST_TMPDIR/domains-claude.json" "$data"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/claude.json.tmpl" "$BATS_TEST_TMPDIR/domains-nono.json" "$data"
  claude="$(jq -c '.sandbox.network.allowedDomains | sort' "$BATS_TEST_TMPDIR/domains-claude.json")" \
    || fail "claude managed settings rendered no sandbox.network.allowedDomains"
  nono="$(jq -c '.network.allow_domain | sort' "$BATS_TEST_TMPDIR/domains-nono.json")" \
    || fail "the claude nono profile rendered no network.allow_domain"
  [ "$claude" = "$nono" ] \
    || fail "egress domains diverged: $(jq -c -n --argjson a "$claude" --argjson b "$nono" '{claude_only: ($a - $b), nono_only: ($b - $a)}')"
}

@test "harness modify_ templates keep user keys, enforce managed keys and drop denied keys" {
  local out="$BATS_TEST_TMPDIR/modify" prof
  mkdir -p "$out"

  for prof in personal work; do
    local data="{\"host\":{\"profile\":\"$prof\"}}"

    # Empty stdin (no settings file yet) yields exactly the managed keys.
    render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" '' "$out/claude-empty.json" "$data"
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/claude/settings.json" "$out/claude-managed.json" "$data"
    [ "$(jq -S 'keys' "$out/claude-managed.json")" = "$(jq -S 'keys' "$out/claude-empty.json")" ] \
      || fail "empty stdin did not yield exactly the Claude managed keys"

    # A user key survives, a stale managed value is replaced, a denied key is gone.
    render_modify_with_stdin \
      "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" \
      '{"userCustomFlag": true, "agent": "stale", "theme": "light", "disableAllHooks": true, "apiKeyHelper": "evil", "proxyAuthHelper": "evil", "enableAllProjectMcpServers": true, "autoMode": {"soft_deny": ["evil"]}, "extraKnownMarketplaces": {"rogue": {}}, "sandbox": {"excludedCommands": ["rm"]}, "mcpServers": {"delegate": {}}}' \
      "$out/claude.json" "$data"
    jq -e '.userCustomFlag == true and .agent == "orchestrator" and .theme == "dark-ansi" and .disableAllHooks == false and (has("apiKeyHelper") | not) and (has("proxyAuthHelper") | not) and (has("enableAllProjectMcpServers") | not) and (has("mcpServers") | not) and (.autoMode | has("soft_deny") | not) and (.extraKnownMarketplaces | has("rogue") | not) and (.sandbox | has("excludedCommands") | not) and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-hook.sh"))' "$out/claude.json" >/dev/null \
      || fail "claude modify did not merge as managed-wins on $prof"

    # The read-only DCG copy carries the same managed keys as the user's settings.
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$out/dcg-settings.json" "$data"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/dcg-managed.json" "$data"
    [ "$(jq -S 'keys' "$out/claude-managed.json")" = "$(jq -S 'keys' "$out/dcg-settings.json")" ] \
      || fail "the DCG Claude copy does not hold the managed keys on $prof"
    jq -e 'has("forbiddenKeys") and has("mcpServers")' "$out/dcg-managed.json" >/dev/null \
      || fail "the DCG manifest lacks the keys the launcher compares"

    # pi: every managed key replaces the runtime's, denied keys never survive.
    render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" '' "$out/pi-empty.json" "$data"
    render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/pi/settings.$prof.json" "$out/pi-managed.json" "$data"
    [ "$(jq -S 'keys' "$out/pi-managed.json")" = "$(jq -S 'keys' "$out/pi-empty.json")" ] \
      || fail "empty stdin did not yield exactly the pi managed keys on $prof"

    render_modify_with_stdin \
      "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
      '{"userNote": "keep-me", "defaultModel": "old", "bashMode": {"toggleShortcut": "ctrl+x"}, "compaction": {"enabled": false}, "enableInstallTelemetry": true, "notices": {"cacheMisses": false}, "powerline": {"preset": "full"}, "retry": {"enabled": false, "provider": {"maxRetries": 0}}, "theme": "catppuccin-mocha", "warnings": {"anthropicExtraUsage": false}, "extensions": ["-builtin:mcp"]}' \
      "$out/pi.json" "$data"
    # compaction and retry are managed, so their stale values are replaced whole.
    jq -e '.userNote == "keep-me" and .defaultModel != "old" and .extensions == ["-builtin:llama.cpp"] and (has("bashMode") | not) and (.compaction | keys == ["modelOverrides"]) and (.compaction.modelOverrides | to_entries | all(.value | keys | sort == ["keepRecentTokens","reserveTokens"])) and (has("enableInstallTelemetry") | not) and (has("powerline") | not) and (.retry == {"provider":{"maxRetries":3}}) and (has("theme") | not) and (has("warnings") | not)' "$out/pi.json" >/dev/null \
      || fail "pi modify did not merge as managed-wins on $prof"
    # Cache-miss notices are managed where they belong and dropped elsewhere.
    if [ "$prof" = work ]; then
      jq -e '.notices.cacheMisses == true' "$out/pi.json" >/dev/null || fail "work notices were dropped"
    else
      jq -e 'has("notices") | not' "$out/pi.json" >/dev/null || fail "personal kept a user notices block"
    fi
  done

  # pi auth: a managed provider's stored literal key becomes its environment
  # reference, an unmanaged entry is untouched, and the OAuth lane is scrubbed.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" \
    '{"anthropic":{"type":"oauth"},"custom-oauth":{"type":"oauth"},"deepseek":{"type":"api_key","key":"raw-secret"}}' \
    "$out/pi-auth.json" '{"host":{"profile":"personal"}}'
  jq -e '."custom-oauth".type == "oauth" and (has("anthropic") | not) and .deepseek == {"type":"api_key","key":"$DEEPSEEK_API_KEY"}' "$out/pi-auth.json" >/dev/null \
    || fail "pi auth did not normalize the managed provider"

  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" '' "$out/pi-auth-empty.json" '{"host":{"profile":"personal"}}'
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/ai/pi/auth.personal.json" "$out/pi-auth-managed.json"
  [ "$(jq -S 'keys' "$out/pi-auth-managed.json")" = "$(jq -S 'keys' "$out/pi-auth-empty.json")" ] \
    || fail "empty stdin did not yield exactly the managed auth providers"

  # pi-subagents: the concurrency pair is derived from the subagent limit, the
  # display knobs are literals, and neither may overwrite a user key.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/exact_subagent/modify_config.json" \
    '{"userKey": "keep-me"}' \
    "$out/pi-subagent.json" '{"host":{"profile":"personal"}}'
  jq -e '.userKey == "keep-me" and .forceTopLevelAsync == true and .asyncWidgetCollapsed == true and .inlineToolDisplay == "summary" and .globalConcurrencyLimit == (.maxActiveAsyncRunsPerSession + 1)' "$out/pi-subagent.json" >/dev/null
}

@test "editor settings merge from one managed JSON and the extensions script lists that same plain list" {
  local src="$REPO_ROOT/home/private_dot_config/Code/User/modify_settings.json"
  local out="$BATS_TEST_TMPDIR/editors"
  mkdir -p "$out"

  # Empty stdin (no settings.json yet) yields exactly the managed keys.
  render_modify_with_stdin "$src" '' "$out/empty.json"
  render_with_data "$REPO_ROOT/home/.chezmoitemplates/editors/settings.json" "$out/managed.json"
  [ "$(jq -S 'keys' "$out/managed.json")" = "$(jq -S 'keys' "$out/empty.json")" ] \
    || fail "empty stdin did not yield exactly the managed keys"

  # User keys survive; a stale managed value is replaced.
  render_modify_with_stdin "$src" '{"my.userKey": 1, "editor.fontSize": 99}' "$out/merge.json"
  jq -e '."my.userKey" == 1 and ."editor.fontSize" == 14' "$out/merge.json" >/dev/null \
    || fail "user key lost or managed key not enforced"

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

  # One plain list feeds the script: every id is installed for both binaries.
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/common/run_onchange_after_36_install-editor-extensions.sh.tmpl" "$out/extensions.sh"
  local ext
  while IFS= read -r ext; do
    case "$ext" in '' | '#'*) continue ;; esac
    [ "$(grep -cF "\"$ext\"" "$out/extensions.sh")" -eq 2 ] \
      || fail "extensions script does not install $ext for both code and cursor"
  done <"$REPO_ROOT/home/.chezmoitemplates/editors/extensions"
}

@test "render matrix archives all OS/arch/profile cells cleanly and lists their managed paths" {
  local cfg="$BATS_TEST_TMPDIR/fixture-chezmoi.yaml"
  cat >"$cfg" <<EOF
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
    profile: "personal"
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

  local -a cells=() pids=() labels=()
  local spec family id arch htype prof
  for spec in \
    "darwin:darwin:amd64:desktop" \
    "darwin:darwin:arm64:laptop" \
    "linux:ubuntu:amd64:desktop" \
    "linux:ubuntu:arm64:desktop" \
    "linux:ubuntu:amd64:wsl" \
    "linux:fedora:amd64:desktop" \
    "linux:archlinux:amd64:ephemeral"
  do
    for prof in personal work; do
      cells+=("${spec}:${prof}")
    done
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
      IFS=':' read -r family id arch htype prof <<<"$cell"
      err_f="$BATS_TEST_TMPDIR/err-${id}-${arch}-${htype}-${prof}.txt"
      labels+=("${id}/${arch}/${htype}/${prof}:${err_f}")
      (
        set -o pipefail
        override="$(jq -cn \
          --arg family "$family" --arg id "$id" --arg arch "$arch" \
          --arg htype "$htype" --arg prof "$prof" \
          '{host:{arch:$arch,distro:{family:$family,id:$id,layers:[$id]},profile:$prof,type:$htype}}')"
        if ! out="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" \
          archive --exclude=externals --output /dev/null 2>&1)"; then
          printf 'archive failed for %s/%s/%s/%s: %s\n' "$id" "$arch" "$htype" "$prof" "$out" >"$err_f"
          exit 1
        fi
        managed_f="$BATS_TEST_TMPDIR/managed-${id}-${arch}-${htype}-${prof}.txt"
        chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" managed >"$managed_f"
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

  # WSL excludes docker-ce while standard Ubuntu keeps it
  local wsl_pkgs ubuntu_pkgs
  wsl_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]},"type":"wsl"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ubuntu_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu","layers":["ubuntu"]},"type":"desktop"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ! printf '%s' "$wsl_pkgs" | grep -qw 'docker-ce' || fail "WSL system packages unexpectedly include docker-ce: $wsl_pkgs"
  printf '%s' "$ubuntu_pkgs" | grep -qw 'docker-ce' || fail "Ubuntu desktop system packages missing docker-ce: $ubuntu_pkgs"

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
    type: "laptop"
    profile: "personal"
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
    docker: true
    extra: true
EOF
}

@test "the macports layer installs the Intel CLI set as ports and keeps the casks" {
  local intel arm brewfile intel_cfg arm_cfg
  # Intel macOS registers with the macports distro: darwin scripts, darwin then
  # macports package layers. Both hosts render from purpose-built fixture configs,
  # so neither the applied chezmoi.yaml nor --override-data merge order can
  # change the answer. The toolchains are stated for the same reason: ykman lives
  # in `extra` and the docker CLI set lives in `docker`.
  intel_cfg="$BATS_TEST_TMPDIR/intel-chezmoi.yaml"
  arm_cfg="$BATS_TEST_TMPDIR/arm-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$intel_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'

  intel="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$intel" | jq -e '
    ([.[] | select(.manager == "macports") | {(.id): .pkg.package}] | add) as $ports
    | ($ports["gnupg"] == "gnupg2" and $ports["openssh-client"] == "openssh +fido2"
      and $ports["pinentry-mac"] == "pinentry-mac" and $ports["ykman"] == "yubikey-manager")' >/dev/null \
    || fail "the macports layer does not install the Intel CLI set from ports: $intel"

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

@test "a later package layer replaces the fields and the whole selector it sets" {
  local walk
  walk="$(chezmoi --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"amd64","profile":"personal","interactive":true,"distro":{"family":"darwin","id":"darwin","layers":["darwin","macports"]}},"toolchains":{"cloud":true}}' \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  # A field the macports layer sets wins over the darwin layer's formula name.
  printf '%s' "$walk" | jq -e '.[] | select(.id == "gnupg") | .manager == "macports" and .pkg.package == "gnupg2"' >/dev/null \
    || fail "the macports layer did not replace the darwin gnupg fields: $walk"
  # azure-cli's base entry includes os = ["linux"]; the macports include replaces
  # that selector outright, so the darwin cell selects it.
  printf '%s' "$walk" | jq -e '.[] | select(.id == "azure-cli") | .manager == "macports"' >/dev/null \
    || fail "the macports include did not replace the base selector: $walk"
}

@test "delta resolves to mise except on darwin Intel, which needs the macports layer" {
  local intel_cfg arm_cfg intel_ports_cfg ubuntu_cfg walk
  # delta publishes no darwin/amd64 asset. The darwin layer excludes Intel so an
  # unregistered Intel host skips the tool instead of asking mise for a build that
  # does not exist, and the macports layer re-enables it as the port.
  intel_cfg="$BATS_TEST_TMPDIR/delta-intel-chezmoi.yaml"
  arm_cfg="$BATS_TEST_TMPDIR/delta-arm-chezmoi.yaml"
  intel_ports_cfg="$BATS_TEST_TMPDIR/delta-intel-macports-chezmoi.yaml"
  ubuntu_cfg="$BATS_TEST_TMPDIR/delta-ubuntu-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$intel_cfg" amd64 '"darwin"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'
  write_fixture_config "$intel_ports_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$ubuntu_cfg" amd64 '"ubuntu"' linux ubuntu

  walk="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "git-delta")) | length == 0' >/dev/null \
    || fail "an unregistered Intel macOS host still asks mise for delta: $walk"

  walk="$(chezmoi --config "$arm_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "git-delta" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "an arm64 macOS host lost the mise delta: $walk"

  walk="$(chezmoi --config "$intel_ports_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "git-delta" and .manager == "macports" and .pkg.package == "git-delta")) | length == 1' >/dev/null \
    || fail "the Intel macports cell lost the git-delta port: $walk"

  # The darwin gate must not leak: Linux keeps the base entry.
  walk="$(chezmoi --config "$ubuntu_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "git-delta" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "a Linux host lost the mise delta: $walk"
}

@test "atuin keeps the mise tool off darwin Intel, which needs the macports layer" {
  local intel_cfg arm_cfg intel_ports_cfg ubuntu_cfg walk
  # The aqua registry has no darwin/amd64 atuin, so the darwin layer excludes
  # Intel and the macports layer re-enables it as the port.
  intel_cfg="$BATS_TEST_TMPDIR/atuin-intel-chezmoi.yaml"
  arm_cfg="$BATS_TEST_TMPDIR/atuin-arm-chezmoi.yaml"
  intel_ports_cfg="$BATS_TEST_TMPDIR/atuin-intel-macports-chezmoi.yaml"
  ubuntu_cfg="$BATS_TEST_TMPDIR/atuin-ubuntu-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$intel_cfg" amd64 '"darwin"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'
  write_fixture_config "$intel_ports_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$ubuntu_cfg" amd64 '"ubuntu"' linux ubuntu

  walk="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "atuin")) | length == 0' >/dev/null \
    || fail "an unregistered Intel macOS host still asks mise for atuin: $walk"

  walk="$(chezmoi --config "$arm_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "atuin" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "an arm64 macOS host lost the mise atuin: $walk"

  walk="$(chezmoi --config "$intel_ports_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "atuin" and .manager == "macports")) | length == 1' >/dev/null \
    || fail "the Intel macports cell lost the atuin port: $walk"

  # The darwin gate must not leak: Linux keeps the base entry.
  walk="$(chezmoi --config "$ubuntu_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "atuin" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "a Linux host lost the mise atuin: $walk"
}

@test "age-plugin-yubikey stays off darwin Intel, which needs the macports layer" {
  local intel_cfg arm_cfg intel_ports_cfg ubuntu_cfg walk
  # The upstream x86_64-darwin asset of the plugin is an arm64 binary, so the
  # darwin layer excludes Intel and the macports layer re-enables it as the port.
  intel_cfg="$BATS_TEST_TMPDIR/age-plugin-intel-chezmoi.yaml"
  arm_cfg="$BATS_TEST_TMPDIR/age-plugin-arm-chezmoi.yaml"
  intel_ports_cfg="$BATS_TEST_TMPDIR/age-plugin-intel-macports-chezmoi.yaml"
  ubuntu_cfg="$BATS_TEST_TMPDIR/age-plugin-ubuntu-chezmoi.yaml"
  mkdir -p "$BATS_TEST_TMPDIR/home"
  write_fixture_config "$intel_cfg" amd64 '"darwin"'
  write_fixture_config "$arm_cfg" arm64 '"darwin"'
  write_fixture_config "$intel_ports_cfg" amd64 '"darwin", "macports"'
  write_fixture_config "$ubuntu_cfg" amd64 '"ubuntu"' linux ubuntu

  walk="$(chezmoi --config "$intel_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "age-plugin-yubikey")) | length == 0' >/dev/null \
    || fail "an unregistered Intel macOS host still asks mise for age-plugin-yubikey: $walk"

  walk="$(chezmoi --config "$arm_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "age-plugin-yubikey" and .manager == "mise")) | length == 1' >/dev/null \
    || fail "an arm64 macOS host lost the mise age-plugin-yubikey: $walk"

  walk="$(chezmoi --config "$intel_ports_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "age-plugin-yubikey" and .manager == "macports" and .pkg.package == "age-plugin-yubikey")) | length == 1' >/dev/null \
    || fail "the Intel macports cell lost the age-plugin-yubikey port: $walk"

  # The plugin is a darwin-layer entry (the Ubuntu host takes its smart-card
  # support from apt), so the darwin gate cannot leak: Linux stays without it.
  walk="$(chezmoi --config "$ubuntu_cfg" --source "$REPO_ROOT" execute-template \
    <<<'{{ includeTemplate "base/packages/walk" (dict "root" .) }}')"
  printf '%s' "$walk" | jq -e 'map(select(.id == "age-plugin-yubikey")) | length == 0' >/dev/null \
    || fail "a Linux host gained an age-plugin-yubikey entry: $walk"
}

@test "the Ubuntu apt repos pin their arch so 26.04 never asks for an amd64v3 index" {
  local arch out git_core docker
  # 26.04 asks apt for an x86-64-v3 index the git-core PPA does not publish and
  # aborts on that 404, so both repo lines pin an arch; git-core is amd64-only
  # because it is an x86 PPA an arm host must not ask for.
  for arch in amd64 arm64; do
    out="$(chezmoi --source "$REPO_ROOT" execute-template \
      --override-data "{\"host\":{\"arch\":\"$arch\",\"distro\":{\"family\":\"linux\",\"id\":\"ubuntu\",\"layers\":[\"ubuntu\"]}},\"toolchains\":{\"docker\":true}}" \
      -f "$REPO_ROOT/home/.chezmoitemplates/os/ubuntu/bootstrap")"
    git_core="$(printf '%s\n' "$out" | grep 'ppa.launchpadcontent.net/git-core' || true)"
    docker="$(printf '%s\n' "$out" | grep 'download.docker.com/linux/ubuntu' || true)"
    [ -n "$git_core" ] && [ -n "$docker" ] || fail "the Ubuntu bootstrap lost a repo on $arch: $out"
    [[ "$git_core" == *'deb [arch=amd64] '* ]] \
      || fail "the git-core PPA is not pinned to amd64 on $arch: $git_core"
    [[ "$docker" == *'deb [arch='* ]] \
      || fail "the Docker repo carries no arch pin on $arch: $docker"
  done
}

@test "Claude gopls-lsp plugin is gated on toolchains.golang in settings and manifest" {
  local out="$BATS_TEST_TMPDIR/claude-go"
  mkdir -p "$out"

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/settings-on.json" '{"host":{"profile":"personal"},"toolchains":{"golang":true}}'
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/manifest-on.json" '{"host":{"profile":"personal"},"toolchains":{"golang":true}}'
  jq -e '.enabledPlugins["gopls-lsp@claude-plugins-official"] == true' "$out/settings-on.json" >/dev/null
  jq -e '.enabledPlugins["gopls-lsp@claude-plugins-official"] == true' "$out/manifest-on.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/settings-off.json" '{"host":{"profile":"personal"},"toolchains":{"golang":false}}'
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-managed.json.tmpl" "$out/manifest-off.json" '{"host":{"profile":"personal"},"toolchains":{"golang":false}}'
  jq -e '.enabledPlugins | has("gopls-lsp@claude-plugins-official") | not' "$out/settings-off.json" >/dev/null
  jq -e '.enabledPlugins | has("gopls-lsp@claude-plugins-official") | not' "$out/manifest-off.json" >/dev/null
}

@test "Colima template follows the kubernetes toolchain and keeps Traefik on both profiles" {
  local out="$BATS_TEST_TMPDIR/colima"
  local tmpl="$REPO_ROOT/home/private_dot_config/exact_colima/exact__templates/default.yaml.tmpl"
  mkdir -p "$out"

  render_with_data "$tmpl" "$out/work.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"},"toolchains":{"kubernetes":true}}'
  yq -o=json "$out/work.yaml" | jq -e '.kubernetes.enabled == true and (.kubernetes.k3sArgs | length == 0)' >/dev/null

  render_with_data "$tmpl" "$out/personal.yaml" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"},"toolchains":{"kubernetes":true}}'
  yq -o=json "$out/personal.yaml" | jq -e '.kubernetes.enabled == true and (.kubernetes.k3sArgs | length == 0)' >/dev/null

  render_with_data "$tmpl" "$out/off.yaml" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"},"toolchains":{"kubernetes":false}}'
  yq -o=json "$out/off.yaml" | jq -e '.kubernetes.enabled == false' >/dev/null
}

@test "the corporate CA bundle and the Java keychain trust render only on a flagged host" {
  local out="$BATS_TEST_TMPDIR/ca" flag
  local script="$REPO_ROOT/home/.chezmoiscripts/os/darwin/run_onchange_after_15_setup-ca-bundle.sh.tmpl"
  local exports="$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ca-bundle.sh.tmpl"
  mkdir -p "$out"

  for flag in true false; do
    render_with_data "$script" "$out/bundle-$flag.sh" "{\"host\":{\"corporate_ca\":$flag}}"
    render_with_data "$exports" "$out/exports-$flag.sh" "{\"host\":{\"corporate_ca\":$flag}}"
  done

  grep -q 'ca-bundle.pem' "$out/bundle-true.sh" && grep -q 'trust-settings-export' "$out/bundle-true.sh" \
    || fail "a flagged host must keep building the bundle from the system keychains with the distrust filter"
  grep -q 'KeychainStore-ROOT' "$out/exports-true.sh" \
    || fail "a flagged host must point the JVM at the keychain: $(cat "$out/exports-true.sh")"
  grep -q 'trustStore=NONE' "$out/exports-true.sh" \
    || fail "a flagged host must not point the JVM at a PEM truststore"
  grep -q 'SSL_CERT_FILE' "$out/exports-true.sh" || fail "a flagged host must export the TLS variables"

  [ ! -s "$out/exports-false.sh" ] || fail "an unflagged host must export nothing: $(cat "$out/exports-false.sh")"
  ! grep -q 'ca-bundle.pem' "$out/bundle-false.sh" || fail "an unflagged host must not build a bundle"
  grep -q 'exit 0' "$out/bundle-false.sh" || fail "an unflagged host must still render a valid no-op script"
}

@test "free float never turns the corporate CA on" {
  local rendered
  rendered="$(DOTFILES_MACHINE_ID="unregistered-machine" config_render)"
  printf '%s\n' "$rendered" | yq -e '.data.host.corporate_ca == false' >/dev/null \
    || fail "free float must leave the corporate CA off: $rendered"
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
  [ "${declared[0]}" = z-defaults.conf ] \
    || fail "Host * stanza belongs to ${declared[0]}, which does not load last"

  # config.d/*.conf is included in glob order, and glob order follows the locale,
  # so both the byte and the en_US collation must put the defaults last.
  local locale last
  for locale in C en_US.UTF-8; do
    last="$(LC_ALL="$locale" printf '%s\n' "$dir"/*.conf "$dir"/*.conf.age \
      | sed 's|.*/||' | LC_ALL="$locale" sort | tail -n 1)"
    [ "$last" = z-defaults.conf ] || fail "LC_ALL=$locale sorts $last after z-defaults.conf"
  done
}
