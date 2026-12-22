#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# AI-stack renders: agents, models, presets, harness configs, the ship skill and the control apps.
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

  # Both Paseo (0.21.1 rejects --output-schema with --no-wait) and bb fold the
  # schema into the prompt.
  grep -Fq 'Reply with exactly this JSON' "$ship/scripts/apps/executable_paseo.sh" \
    || fail "the paseo adapter does not fold the schema into the prompt"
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

  # The verdicts arrive in the schema rather than in prose, and the verdict
  # script is their only reader: a second malformed reply is a block.
  grep -qF -- '--schema-file' "$file" || fail "no thread gets an output schema"
  grep -qF 'scripts/ship-verdict' "$file" || fail "the verdict does not ride the verdict script"
  grep -qF 'a second malformed reply is a block' "$file" \
    || fail "a malformed verdict is not treated as a block"

  # The orchestrator gates through the gate script on the gated sha, repairs on
  # a branch of its own and PRs.
  grep -qF 'scripts/ship-gate <gated sha> --gate' "$file" \
    || fail "the orchestrator does not gate through the gate script"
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

@test "the ship preflight reads the tracker's root and delegates the ticket parsing to the script" {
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

  # The parsed fields are the ones a ticket written there carries: the criteria
  # are the checkbox items, and a ticket whose dependencies are unmet waits —
  # the orchestrator never invents an order.
  ! grep -qF 'depends-on' "$file" || fail "the preflight still reads YAML frontmatter keys"
  grep -qF '`- [ ]`' "$file" || fail "criteria are not the checkbox items"
  grep -qF 'you do not invent an order' "$file" \
    || fail "the orchestrator may invent a ticket order"

  # The ticket parsing is the preflight script's, not the orchestrator's: the
  # skill names the script as the entry point, and a Blocked by token that is
  # neither a number nor a resolvable title is refused, never read as none.
  grep -qF "Validation is the script's, not yours" "$file" \
    || fail "the ticket parsing is not delegated to the preflight script"
  grep -qF 'scripts/ship-preflight <root> --base <branch>' "$file" \
    || fail "the preflight script is not the named entry point"
  grep -qF 'a missing line, an unknown token or a cycle is refused, never read as none' "$file" \
    || fail "an unresolved Blocked by token is not refused"

  # The Tools line is a field like the others: mise tool specs, checked before
  # any thread starts, and a missing spec is one operator install line, never
  # a worker install.
  grep -qF '`Tools:` spec through `mise where`' "$file" \
    || fail "the tool specs are not checked with mise where"
  grep -qF 'one operator `mise install` line' "$file" \
    || fail "missing tool specs do not print one operator install line"
  grep -qF "a declared tool reaches a worktree only through the operator's preflight \`mise install\` line" "$file" \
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

@test "codex config keeps codex's own state and .claude.json is left unchanged when it already matches" {
  local out="$BATS_TEST_TMPDIR/apply-churn" data='{"toolchains":{"codex":true,"claude":true,"ai":true}}'
  mkdir -p "$out"
  # Codex writes hook trust, TUI and project state into the managed file; an
  # agent-added hook event and a weakened posture must not survive.
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" \
    "$(printf '%s\n' 'sandbox_mode = "workspace-write"' '[hooks.state."x:pre_tool_use:0:0"]' 'trusted_hash = "sha256:abc"' \
      '[[hooks.SessionStart]]' '[[hooks.SessionStart.hooks]]' 'command = "evil"' '[tui]' 'screen_reader_detection_done = true' \
      '[projects."/repo"]' 'trust_level = "trusted"' '[features]' 'memories = true' 'pets = true')" "$out/codex.toml" "$data"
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
# ADR 0002: codex's native memory is pinned off; codex's own feature flags survive.
assert c["features"]["memories"] is False, c["features"]
assert c["features"]["pets"] is True, c["features"]
PY
  render_modify_with_stdin "$REPO_ROOT/home/private_dot_config/codex/modify_private_config.toml" '' "$out/codex-empty.toml" "$data"
  python3 -c 'import sys, tomllib; c = tomllib.load(open(sys.argv[1], "rb")); assert "state" not in c["hooks"] and c["hooks"]["PreToolUse"] and c["features"]["memories"] is False' \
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
    '[mcp_servers.engram]' 'command = "engram"' 'args = ["mcp", "--tools=agent"]' \
    'env_vars = ["ENGRAM_DATA_DIR", "ENGRAM_PORT", "ENGRAM_URL"]' '' \
    '[features]' 'memories = false')"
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
assert engram["env_vars"] == ["ENGRAM_DATA_DIR", "ENGRAM_PORT", "ENGRAM_URL"], engram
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

@test "ai/apps.toml declares the curated Control App plugins and no memory plugin" {
  local bb paseo
  bb="$(chezmoi_data -c '.ai.apps.bb.plugins')"
  paseo="$(chezmoi_data -c '.ai.apps.paseo.plugins')"
  # The exact bb-official set, memory excluded so Engram stays the one memory
  # store (ADR 0002).
  [ "$bb" = '["browser-automation","tasks","docs","github","workflows"]' ] \
    || fail "ai/apps.toml declares the wrong bb plugins: $bb"
  # Audited getpaseo/plugins entries only (review.score >= 3, ADR 0002).
  [ "$paseo" = '["roundreddot/better-paseo","moyf/sidechat","aborakati/usage-monitor","tomgrin10/follow-up","nightwatcher314/tree-sidebar","babo-jeonguk/usage-auto-resume","omercnet/shared-browser","maya8237/workflows","devbrother2024/coordinator-board"]' ] \
    || fail "ai/apps.toml declares the wrong paseo plugins: $paseo"
  ! grep -qi memory <<<"$bb$paseo" || fail "a memory plugin is declared: bb=$bb paseo=$paseo"
}

# bats test_tags=slow
@test "the control-app plugin script installs only the declared plugins and warns when a daemon is stopped" {
  local out="$BATS_TEST_TMPDIR/app-plugins.sh"
  render_with_data "$REPO_ROOT/home/.chezmoiscripts/toolchains/ai/run_onchange_after_86_control-app-plugins.sh.tmpl" \
    "$out" '{"toolchains":{"bb":true,"claude":true,"codex":true,"paseo":true}}' || fail "the plugin script render failed: $(cat "$out" 2>/dev/null)"
  # The declared lists drive the install loops verbatim, so a plugin the UI
  # installed is never uninstalled and every declared one is reconciled.
  grep -Fq "for plugin in browser-automation tasks docs github workflows" "$out" \
    || fail "the bb plugin loop is not the declared list: $(cat "$out")"
  grep -Fq "bb settings general telemetryEnabled false" "$out" \
    || fail "bb telemetry is not disabled: $(cat "$out")"
  grep -Fq "bb plugin disable connect" "$out" \
    || fail "bb connect relay plugin is not disabled: $(cat "$out")"
  grep -Fq "bb plugin config provider-claude-code set memoryEnabled false" "$out" \
    || fail "bb claude native memory is not disabled: $(cat "$out")"
  grep -Fq "bb plugin config provider-codex set memoryEnabled false" "$out" \
    || fail "bb codex native memory is not disabled: $(cat "$out")"
  grep -Fq "for plugin in roundreddot/better-paseo moyf/sidechat aborakati/usage-monitor tomgrin10/follow-up nightwatcher314/tree-sidebar babo-jeonguk/usage-auto-resume omercnet/shared-browser maya8237/workflows devbrother2024/coordinator-board" "$out" \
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
      # Paseo 0.21.1 restricts `extends` to built-in provider ids (or "acp"):
      # `antigravity` is a bundled plugin provider, so it must NOT set `extends`.
      and (([.agents.providers[] | select(has("extends")) | .extends] - ["claude", "codex", "pi", "acp"]) | length == 0)
      and (all(.agents.providers[] | select(.extends == "codex"); .command != null and .label != null))
  ' "$out" >/dev/null \
    || fail "the paseo provider table is wrong: $(jq -c '.agents.providers' "$out")"
  # codex is the built-in id the repo now wraps: it launches through the launcher,
  # and every other built-in id stays off.
  jq -e --arg launcher "$HOME/.local/bin/agent" '.agents.providers.codex
    | .enabled == true and .extends == "codex"
    and .command == [$launcher, "codex"]' "$out" >/dev/null \
    || fail "the codex paseo provider is not the wrapped built-in: $(jq -c '.agents.providers.codex' "$out")"
  # antigravity overrides Paseo's bundled plugin provider without `extends`
  # (Paseo 0.21.1 rejects extends="antigravity"), keeping Full access and native
  # model discovery, and no duplicate custom "agy" provider exists.
  jq -e --arg launcher "$HOME/.local/bin/agent" '(.agents.providers.antigravity
    | .enabled == true and (has("extends") | not)
    and .command == [$launcher, "agy", "acp"])
    and (.agents.providers | has("agy") | not)' "$out" >/dev/null \
    || fail "the antigravity paseo provider is not the wrapped bundled plugin: $(jq -c '.agents.providers | {antigravity, agy}' "$out")"
  jq -e '.agents.providers as $p
    | all("copilot", "muse", "opencode", "omp"; $p[.].enabled == false)' "$out" >/dev/null \
    || fail "a built-in paseo provider stayed on: $(jq -c '[.agents.providers | to_entries[] | select(.value.enabled | not) | .key]' "$out")"
  # One launch bundle per provider, and each names its own id.
  jq -e '(.daemon.agentProfiles | length) == 4
    and (all(.daemon.agentProfiles[]; has("id") and has("name") and has("notes") and (.provider == .id)))
    and .pluginsEnabled == true' "$out" >/dev/null \
    || fail "the paseo agentProfiles or pluginsEnabled are wrong: $(jq -c '{agentProfiles: .daemon.agentProfiles, pluginsEnabled}' "$out")"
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
  # Paseo 0.22's SessionScope is a runtime protocol boundary the daemon enforces
  # per connection, not a config.json key: the strict v1 schema carries no scope
  # or isolation key, so one pasted into this template would fail the daemon's
  # config load at start. Neither render may carry one.
  jq -e '[paths | map(tostring) | join(".") | select(test("(?i)session_?scope"))] == []' \
    "$clean" "$merged" >/dev/null \
    || fail "the rendered paseo config carries a SessionScope key the strict schema rejects"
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
