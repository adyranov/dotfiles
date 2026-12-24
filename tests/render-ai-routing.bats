#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# AI routing renders: the role roster, model and effort mappings, presets, and the catalogs that decide what each host runs.

# bats test_tags=slow
@test "every role agent file under an exact harness tree reaches the target state" {
  local targets role src target pi=0 claude=0
  targets="$(managed_targets)" || fail "chezmoi managed failed: $targets"
  while IFS= read -r role; do
    # A harness has no agent file for every role (pi's main session is
    # APPEND_SYSTEM.md), so each tree's sources say which targets must exist: a
    # nested .chezmoiignore re-including the roster by name may not drop one.
    for src in \
      "home/private_dot_config/private_claude/exact_agents/$role.md.tmpl:.config/claude/agents/$role.md" \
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
    render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/exact_agents/${role}.md.tmpl" "$file" "$data"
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
    "claude": "home/private_dot_config/private_claude/exact_agents/{role}.md.tmpl",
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
        for server, marker in (("engram", "mem_"),):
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

  render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/exact_agents/orchestrator.md.tmpl" "$out/cedar/orchestrator.md" "$accounts_data"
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
      for f in "$REPO_ROOT/home/private_dot_config/private_claude/exact_agents"/*.md.tmpl \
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
      render_with_data "$REPO_ROOT/home/private_dot_config/private_claude/exact_agents/orchestrator.md.tmpl" "$out/$case_name/orchestrator.md" \
        '{"host":{"ai_accounts":[]},"toolchains":{"pi":true,"claude":true,"agy":false}}'
      grep -Fq -- '- **worker** (claude)' "$out/$case_name/orchestrator.md" \
        || fail "the orchestrator roster did not fall back to claude when pi has no accounts: $(grep '\*\*worker\*\*' "$out/$case_name/orchestrator.md")"
    fi

    for settings in "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
      "$REPO_ROOT/home/private_dot_config/private_claude/modify_settings.json"; do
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
