#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'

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

@test "AI presets and roles cross-references are valid across personal and work profiles" {
  python3 - "$REPO_ROOT" <<'PY'
import pathlib, sys, tomllib

root = pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai"
models = tomllib.loads((root / "models.toml").read_text())["ai"]
roles = tomllib.loads((root / "roles.toml").read_text())["ai"]
mcp = tomllib.loads((root / "mcp.toml").read_text())["ai"]["mcp"]["servers"]
libs = tomllib.loads((root / "libraries.toml").read_text())["ai"]["libraries"]["skills"]

shared_skills = {s for lib in libs.values() for s in lib.get("include", [])}
# A driver skill ends in a push and hands off to other skills; child tool_sets
# deny delegation, so no non-orchestrator role can execute one.
DRIVER_SKILLS = {"lfg"}
for role_name, rd in roles["roles"].items():
    for s in rd.get("skills", []):
        if s != "*" and s not in shared_skills:
            sys.exit(f"role {role_name} references unknown skill {s}")
        if role_name != "orchestrator" and s in DRIVER_SKILLS:
            sys.exit(f"role {role_name} lists driver skill {s}")
    for m in rd.get("mcps", []):
        if m not in mcp:
            sys.exit(f"role {role_name} references unknown MCP {m}")
    # Workers must never receive delegation tools
    if role_name != "orchestrator":
        for agent, tools in roles["tool_sets"][rd["tools"]].items():
            for forbidden in ("subagent", "Agent", "task"):
                if forbidden in tools:
                    sys.exit(f"worker {role_name} tool_set grants {forbidden} on {agent}")

# Every role names its own pi extension list here; a role without one is a role
# whose Paseo session would load nothing or everything, and nothing about that
# failure is visible in the output.
for role_name, rd in roles["roles"].items():
    if "pi_extensions" not in rd:
        sys.exit(f"role {role_name} has no pi_extensions key")

# The three tiers; only the orchestrator writes memory.
SANDBOX_TIERS = {"orchestrator", "worker", "readonly"}
ENGRAM_WRITE = {"mem_save", "mem_update", "mem_suggest_topic_key"}
claude_plugins = {p["id"] for p in tomllib.loads((root / "agents/claude.toml").read_text())["ai"]["agents"]["claude"]["plugins"]["enabled"]}
for role_name, rd in roles["roles"].items():
    if rd.get("sandbox") not in SANDBOX_TIERS:
        sys.exit(f"role {role_name} sandbox {rd.get('sandbox')!r} is not one of {sorted(SANDBOX_TIERS)}")
    engram_tools = set(rd.get("engram_tools") or [])
    if not engram_tools:
        sys.exit(f"role {role_name} lists no engram_tools")
    if role_name == "orchestrator":
        if not ENGRAM_WRITE <= engram_tools:
            sys.exit(f"orchestrator lacks engram write tools {sorted(ENGRAM_WRITE - engram_tools)}")
    elif engram_tools & ENGRAM_WRITE:
        sys.exit(f"read-only role {role_name} lists engram write tools {sorted(engram_tools & ENGRAM_WRITE)}")
    # No role may reach a tool that asks the owner a question, in
    # either harness's allowlist.
    for entry in list(rd.get("pi_extensions") or []) + list(rd.get("claude_plugins") or []):
        if "ask" in entry.lower():
            sys.exit(f"role {role_name} allowlists the ask-user entry {entry}")
    unknown = set(rd.get("claude_plugins") or []) - claude_plugins
    if unknown:
        sys.exit(f"role {role_name} names plugins ai.agents.claude.plugins does not enable: {sorted(unknown)}")
# Ponytail is the worker's lint loop, never the reviewer's.
if any("ponytail" in e for e in roles["roles"]["reviewer"].get("pi_extensions") or []):
    sys.exit("reviewer pi_extensions still load ponytail")

# The curated roles: which harness runs each role on each host profile. The
# role is the key, so a role cannot be paired twice and a missing one is visible.
# Every role the library declares must be paired on every profile, so a new role
# cannot land unpaired, and each agent must be a harness that profile has, with no
# agent repeated for one role. The draft pairing is the reviewed one, so a pair
# removed or added here is a scope change, not a typo.
PAIR_AGENTS = {"personal": {"claude", "pi"}, "work": {"cursor", "pi"}}
paseo = tomllib.loads((root / "paseo.toml").read_text())["ai"]["paseo"]
for prof_name, prof in paseo["profiles"].items():
    if prof_name not in PAIR_AGENTS:
        sys.exit(f"paseo.toml profiles carry unknown host profile {prof_name}")
    role_map = prof["roles"]
    unpaired = sorted(set(roles["roles"]) - set(role_map))
    if unpaired:
        sys.exit(f"paseo profile {prof_name} leaves these ai.roles unpaired: {unpaired}")
    for role_name, agents in role_map.items():
        if role_name not in roles["roles"]:
            sys.exit(f"paseo profile {prof_name} names unknown role {role_name}")
        if not agents:
            sys.exit(f"paseo profile {prof_name}/{role_name} lists no harness")
        if len(set(agents)) != len(agents):
            sys.exit(f"paseo profile {prof_name}/{role_name} repeats an agent: {agents}")
        for agent in agents:
            if agent not in PAIR_AGENTS[prof_name]:
                sys.exit(f"paseo pair {prof_name}/{agent}-{role_name} is not a harness of that profile")


for prof_name, prof in models["profiles"].items():
    # A pinned role names one "provider/model:thinking" route, so it must name a
    # real role and a model that profile actually lists.
    routes = prof.get("role_routes", {})
    providers = prof.get("providers", {})
    for role_name, spec in routes.items():
        if role_name not in roles["roles"]:
            sys.exit(f"{prof_name}.role_routes names unknown role {role_name}")
        provider, rest = spec.split("/", 1)
        model = rest.rsplit(":", 1)[0] if ":" in rest else rest
        if provider not in providers:
            sys.exit(f"{prof_name}.role_routes.{role_name} names provider {provider}, not a provider of that profile")
        if model not in providers[provider]:
            sys.exit(f"{prof_name}.role_routes.{role_name} routes {provider}/{model}, which {provider} does not list")
    # A pinned role keeps its own route, never the default one. Home review is
    # a frontier OpenRouter model; at work it must differ from the workers' model,
    # so a review is not the worker's own model grading itself.
    def route(role_name):
        pinned = routes.get(role_name)
        if pinned:
            return pinned
        return prof["presets"][prof["default_preset"]]["tiers"][roles["roles"][role_name]["tier"]][0]

    if prof_name == "personal" and route("reviewer").split("/", 1)[0] != "openrouter":
        sys.exit(f"personal reviewer route {route('reviewer')} does not use the openrouter provider")
    if prof_name == "work":
        reviewer_model = route("reviewer").split("/", 1)[1].rsplit(":", 1)[0]
        worker_model = route("worker").split("/", 1)[1].rsplit(":", 1)[0]
        if reviewer_model == worker_model:
            sys.exit(f"work reviewer runs the workers' own model {reviewer_model}")
        # The pi orchestrator is the Copilot fallback for the Cursor pair, so its
        # route is pinned rather than left to the profile default.
        if routes.get("orchestrator") != route("orchestrator"):
            sys.exit(f"work orchestrator route {route('orchestrator')} is not its pinned {routes.get('orchestrator')}")
    valid = {f"{p}/{m}" for p, ms in providers.items() for m in ms}
    served = {}
    for sp_id, sp in prof.get("serving", {}).items():
        for m in sp.get("models", []):
            valid.add(f"{sp_id}/{m['id']}")
            served[f"{sp_id}/{m['id']}"] = m
    for preset_name, preset in prof.get("presets", {}).items():
        for tier_name, specs in preset.get("tiers", {}).items():
            assert specs, f"{prof_name}.{preset_name}.{tier_name} is empty"
            for spec in specs:
                prov, rest = spec.split("/", 1)
                mid = rest.rsplit(":", 1)[0] if ":" in rest else rest
                ref = f"{prov}/{mid}"
                if ref not in valid:
                    sys.exit(f"{prof_name}.{preset_name}.{tier_name} references unlisted model {ref}")
                # A served model's efforts are the only thinking levels its chat
                # template takes; infer01's qwen template has no off level at all.
                efforts = served.get(ref, {}).get("efforts")
                thinking = rest.rsplit(":", 1)[1] if ":" in rest else "off"
                if efforts and thinking not in efforts:
                    sys.exit(f"{ref} tier {tier_name} asks thinking={thinking}, model takes {efforts}")
PY
}

@test "rendered AI JSON/YAML configs parse cleanly and uphold OAuth/parity invariants on personal and work" {
  local prof out
  for prof in personal work; do
    local data="{\"host\":{\"profile\":\"$prof\"}}"
    # Compaction is derived from each declared serving model: reserve = 2 x
    # max_output, keepRecent from the model's own preference. Expected here from
    # the same source, per profile, so a model change moves both sides at once.
    local want_compaction
    want_compaction="$(python3 -c '
import json, sys, tomllib
serving = tomllib.load(open(sys.argv[1], "rb"))["ai"]["profiles"][sys.argv[2]].get("serving", {})
out = {}
for sid, sp in serving.items():
    for m in sp.get("models") or []:
        key = sid + "/" + m["id"]
        out[key] = {
            "reserveTokens": 2 * int(m.get("max_output") or 8192),
            "keepRecentTokens": int(m.get("compaction_keep_recent") or 20000),
        }
print(json.dumps({"modelOverrides": out}))
' "$REPO_ROOT/home/.chezmoidata/ai/models.toml" "$prof")"
    out="$BATS_TEST_TMPDIR/$prof"
    mkdir -p "$out"

    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" "$out/pi.json" "$data"
    jq -e '.defaultModel and .subagents.disableBuiltins == true and (.enabledModels | map(startswith("anthropic/")) | any | not)' "$out/pi.json" >/dev/null
    # Package roster derives from the data: entries scoped by `profiles` drop out.
    # Compared as a full list, derived here, so no roster is duplicated in a test.
    local want_pkg_srcs
    want_pkg_srcs="$(python3 -c '
import json, sys, tomllib
pkgs = tomllib.load(open(sys.argv[1], "rb"))["ai"]["agents"]["pi"]["packages"]
prof = sys.argv[2]
out = []
for p in pkgs:
    if isinstance(p, dict):
        if p.get("profiles") and prof not in p["profiles"]:
            continue
        name = p["name"]
    else:
        name = p
    out.append(name if ":" in name else f"npm:{name}")
print(json.dumps(sorted(out)))
' "$REPO_ROOT/home/.chezmoidata/ai/agents/pi.toml" "$prof")"
    jq -e '[.packages[] | select(type == "object") | has("profiles")] | any | not' "$out/pi.json" >/dev/null \
      || fail "$prof pi packages leaked the profiles scoping key"

    # Lean core: a working main session (the write tool set plus codemode and
    # tool_search), wired to the skill library by absolute path, with the
    # role-only package entries loading no extension there. Warming is off only
    # when every default-preset tier is self-hosted (personal/qwen; work/copilot
    # is remote). The four display knobs are quiet-by-default, so notices only
    # carry reasoningDrops where cost notices are emitted at all.
    local want_warming=off want_notices=null want_skills
    want_skills="$(python3 -c '
import json, sys, tomllib
names = tomllib.load(open(sys.argv[1], "rb"))["ai"]["agents"]["pi"]["skills"]
print(json.dumps([f"{sys.argv[2]}/.local/share/agents/skills/{n}" for n in names]))
' "$REPO_ROOT/home/.chezmoidata/ai/agents/pi.toml" "$HOME")"
    if [ "$prof" = work ]; then
      want_warming=streaming
      want_notices='{"cacheMisses":true,"compactionCosts":true,"reasoningDrops":true}'
    fi
    jq -e --arg warm "$want_warming" --argjson notices "$want_notices" --argjson compaction "$want_compaction" --argjson pkgSrcs "$want_pkg_srcs" --argjson wantSkills "$want_skills" '
      .defaultTools == ["read","grep","find","ls","bash","edit","write","codemode","tool_search"]
      and .skills == $wantSkills
      and .extensions == ["-builtin:llama.cpp"]
      and .defaultProjectTrust == "never"
      and .cacheWarming == $warm
      and .notices == $notices
      and .hideThinkingBlock == true
      and .fullscreenExitOutput == "resume-hint"
      and .branchSummary == {"skipPrompt": true}
      and .compaction == $compaction
      and .retry.provider.maxRetries == 3
      and ([.packages[] | if type == "string" then . else .source end] | sort) == $pkgSrcs
      and ([.packages[] | select(type == "object") | .source] | length) >= 1
      # Object packages come in two kinds: role-only entries carry extensions = []
      # so they load nothing in the main session, and profiles-scoped entries carry
      # no extensions key at all. Both must be in the main session.
      and ([.packages[] | select(type == "object") | (.extensions // [])] | all(. == []))
    ' "$out/pi.json" >/dev/null || fail "pi lean-core invariants failed on $prof"

    render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$out/claude.json" "$data"
    # No orchestrator agent and no subagent concurrency cap, so a plain
    # session keeps the built-in read-only helpers (Explore, Plan) and denies
    # only the built-in agents that can write.
    jq -e '(has("agent") | not)
      and .disableAllHooks == false
      and (.hooks.PreToolUse | length > 0)
      and (.fallbackModel | type == "array")
      and (has("mcpServers") | not)
      and (.env | has("CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS") | not)
      and (.permissions.deny | sort) == ["Agent(fork)", "Agent(general-purpose)"]
      # Regression guard: this env var switches Explore off along with Plan.
      and (.env | has("CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS") | not)' "$out/claude.json" >/dev/null \
      || fail "claude settings on $prof keep an orchestrator agent, a subagent cap, a disabled built-in helper, or a writable built-in agent"

    render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json" "$out/claude-dot.json" "$data"
    jq -e '.mcpServers.codegraph.command == "codegraph" and .mcpServers.engram.command == "engram" and (.mcpServers | has("delegate") | not)' "$out/claude-dot.json" >/dev/null

    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl" "$out/pi-models.json" "$data"
    jq -e '.providers.local.models | length > 0' "$out/pi-models.json" >/dev/null

    render_with_data "$REPO_ROOT/home/private_dot_config/exact_shell/exact_exports.d/ai-agents.sh.tmpl" "$out/ai-agents.sh" "$data"
    sh -n "$out/ai-agents.sh"
  done

  # Local LLM engine selection is OS/arch-driven: darwin/arm64 -> omlx, elsewhere -> llamacpp
  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-arm.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  jq -e '.engine == "omlx" and (.port > 0) and (.models | length > 0)' "$BATS_TEST_TMPDIR/local-arm.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-intel.json" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  jq -e '.engine == "llamacpp" and (.port > 0) and (.models | length > 0)' "$BATS_TEST_TMPDIR/local-intel.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/local-llm/config.json.tmpl" "$BATS_TEST_TMPDIR/local-zero-warmup.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"},"ai":{"profiles":{"personal":{"serving":{"local":{"omlx_bench_warmup_runs":0}}}}}}'
  jq -e '.omlx_bench_warmup_runs == 0' "$BATS_TEST_TMPDIR/local-zero-warmup.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/llama.cpp/models.ini.tmpl" "$BATS_TEST_TMPDIR/models.ini" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"},"toolchains":{"ai":true}}'
  grep -Fq 'version = 1' "$BATS_TEST_TMPDIR/models.ini"
  grep -Fq 'flash-attn = auto' "$BATS_TEST_TMPDIR/models.ini"
}

@test "rendered pi presets.json routes every role of each switchable preset on both profiles" {
  local roles prof out data want have
  # The roster and the preset list come from the shared data, never lists repeated here.
  roles="$(python3 -c 'import json,sys,tomllib; print(json.dumps(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  for prof in personal work; do
    data="{\"host\":{\"profile\":\"$prof\"}}"
    out="$BATS_TEST_TMPDIR/presets-$prof.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl" "$out" "$data"
    # The footer reads this file for the active-preset match and for the route it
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

    # A role pinned in the profile's role_routes holds that route in every entry,
    # so /preset cannot move it onto the workers' model. Expected route resolved
    # from the same data, through the same pi provider alias the renderer uses.
    python3 - "$REPO_ROOT" "$out" "$prof" <<'PYPIN' || fail "$prof: a role pinned in role_routes does not hold its route in every entry"
import json, sys, tomllib

root, rendered, prof_name = sys.argv[1], sys.argv[2], sys.argv[3]
models = tomllib.loads(open(root + "/home/.chezmoidata/ai/models.toml", "rb").read().decode())["ai"]
prof = models["profiles"][prof_name]
aliases = {name: p.get("pi_alias", name) for name, p in models["providers"].items()}
table = json.load(open(rendered))
problems = []
for role, spec in prof.get("role_routes", {}).items():
    provider, rest = spec.split("/", 1)
    model, _, thinking = rest.rpartition(":")
    want = f"{aliases.get(provider, provider)}/{model}:{thinking or 'off'}"
    seen = {entry[role] for entry in table.values()}
    if seen != {want}:
        problems.append(f"{role}: pinned to {spec} renders {sorted(seen)}, want {want}")
if problems:
    sys.exit("\n".join(problems))
PYPIN
  done

  # extensions/* ignores everything else in pi's agent dir, so the footer is only
  # managed if it is re-included by name; the remove list must not eat it either.
  toolchain_enabled pi || skip "pi toolchain disabled"
  local managed removed
  managed="$(chezmoi --source "$REPO_ROOT" managed --exclude=externals)"
  for out in .config/pi/agent/extensions/lean-footer/index.ts .config/pi/agent/presets.json; do
    printf '%s\n' "$managed" | grep -Fqx "$out" || fail "pi lean-footer path not managed: $out"
  done
  removed="$(chezmoi --source "$REPO_ROOT" execute-template -f "$REPO_ROOT/home/.chezmoiremove.tmpl")"
  ! printf '%s\n' "$removed" | grep -Eq 'lean-footer|pi/agent/presets\.json' || fail "remove list drops a live lean-footer path"
}

@test "retired harness trees are pruned on apply and not masked by the ignore rules" {
  local out="$BATS_TEST_TMPDIR/prune" path
  mkdir -p "$out"

  # Whole trees the retired omp and OpenCode harnesses left on hosts, including
  # their state dirs and stale credentials. Each must be pruned in plain and
  # /** form: the plain entry alone spares everything under the directory.
  local retired=(
    .omp
    .config/omp
    .cache/omp
    .local/share/omp
    .local/state/omp
    # Retired shared skills folder (skills live in ~/.local/share/agents/skills
    # now), pruned so nothing keeps serving skills out of it.
    .config/agents/skills
    .config/opencode
    # Claude's retired per-harness role folder. `--agent` now reads the per-role
    # folder, so a leftover here would still load and shadow it for any harness
    # that scans the directory.
    .config/claude/agents
    .cache/opencode
    .local/share/opencode
    .local/state/opencode
    .config/agents/libraries/extensions/opencode-engram
  )

  render_with_data "$REPO_ROOT/home/.chezmoiremove.tmpl" "$out/remove"
  for path in "${retired[@]}"; do
    grep -Fqx "$path" "$out/remove" || fail "remove list is missing $path"
    grep -Fqx "$path/**" "$out/remove" || fail "remove list is missing the recursive prune for $path"
  done

  # The prune list is the only thing that deletes these targets. An ignore rule
  # naming the same path hides it from the remove pass and leaves the tree in
  # place, so no retired path may appear in the rendered ignore rules either.
  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$out/ignore"
  for path in "${retired[@]}"; do
    ! grep -qF "$path" "$out/ignore" || fail "ignore rules still cover $path, so it is never pruned"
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

@test "every worker role in roles.toml renders cleanly for pi and claude" {
  local role out="$BATS_TEST_TMPDIR/roles"
  mkdir -p "$out"
  # The roster is whatever the shared data says, never a list repeated here.
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(r for r in tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"] if r != "orchestrator")))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  # The read-only explorer is pi's only spawnable agent, so the files
  # present are the pi roster. Every other role is a launcher `--role` session.
  local pi_agents
  pi_agents="$(cd "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" && printf '%s\n' *.md.tmpl)"
  [ "$pi_agents" = "explorer.md.tmpl" ] || fail "pi renders subagent files it retired: $pi_agents"
  for tmpl in $pi_agents; do
    role="${tmpl%.md.tmpl}"
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/$tmpl" "$out/pi-${role}.md"
    grep -Fq "name: $role" "$out/pi-${role}.md"
    grep -Fq "subagentOnlyExtensions:" "$out/pi-${role}.md" && grep -Fq "/.config/dcg/pi-guard.ts" "$out/pi-${role}.md" || fail "pi role $role missing subagentOnlyExtensions pi-guard.ts"

    # Each role carries its own explicit extension entry files: an explicit list
    # is what stops pi from loading every installed package into the child.
    grep -Eq '^extensions:' "$out/pi-${role}.md" || fail "pi role $role missing extensions: line"
    local exts want_exts
    exts="$(sed -n 's/^extensions:[[:space:]]*//p' "$out/pi-${role}.md" | head -n 1)"
    # Expected list comes from the role's own pi_extensions: a hand-written case
    # per role would silently hand a new role whatever the fallback branch says. An
    # empty list must render `[]`, because a bare `extensions:` means ambient
    # loading in pi-subagents — the opposite of "load nothing".
    want_exts="$(python3 -c 'import sys,tomllib; d=tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"][sys.argv[2]].get("pi_extensions",[]); print(",".join(d) if d else "[]")' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml" "$role")"
    # Stripping the expected absolute prefix also proves the paths are absolute.
    exts="$(printf '%s' "$exts" | sed "s|$HOME/.config/pi/agent/npm/node_modules/||g; s|, |,|g")"
    [ "$exts" = "$want_exts" ] || fail "pi role $role extensions: [$exts] (want [$want_exts])"
  done

  for role in $roles; do
    render_with_data "$REPO_ROOT/home/private_dot_local/share/agents/roles/${role}/.claude/exact_agents/${role}.md.tmpl" "$out/claude-${role}.md" '{"host":{"profile":"personal"}}'
    grep -Fq "name: $role" "$out/claude-${role}.md"
  done
  grep -Fq "mcp__codegraph__*" "$out/claude-explorer.md" || fail "claude explorer missing mcp__codegraph__* tool"
  grep -Fq "mcp__engram__mem_search" "$out/claude-reviewer.md" || fail "claude reviewer missing mcp__engram__mem_search"
  ! grep -Fq "mcp__plugin_engram" "$out/claude-reviewer.md" || fail "claude reviewer still uses plugin engram prefix"
  ! grep -Fq "mem_save" "$out/claude-reviewer.md" || fail "claude reviewer should not receive mem_save"
  # Codegraph reaches pi through pi's built-in MCP selector, not the adapter proxy tool.
  grep -Fq "mcp:codegraph" "$out/pi-explorer.md" || fail "pi explorer missing mcp:codegraph selector"
  ! grep -Eq 'web_search|web_fetch|fetch_content' "$out/pi-explorer.md" || fail "pi explorer has web tools"
  ! grep -Eq '^tools:.*(Edit|Write)' "$out/claude-reviewer.md" || fail "claude reviewer must not receive edit tools"
  ! grep -Eq '^tools:.*mem_' "$out/pi-explorer.md" || fail "pi explorer should not receive engram tools"

  # A role whose model comes from an extension-provided provider must load that
  # extension even with an empty own list: the extension registers the provider,
  # so `extensions: []` alone would leave the route unresolvable.
  local cursor_data='{"host":{"profile":"work"},"ai":{"profiles":{"work":{"default_preset":"cursor"}}}}'
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents/explorer.md.tmpl" "$out/pi-cursor-explorer.md" "$cursor_data"
  grep -Fq 'model: cursor/' "$out/pi-cursor-explorer.md" || fail "cursor preset did not route the explorer to a cursor model"
  grep -Fq 'pi-cursor-sdk/dist/index.js' "$out/pi-cursor-explorer.md" \
    || fail "cursor-routed role did not load the provider extension"
}

@test "rendered researcher is web-only in pi and Claude" {
  local out="$BATS_TEST_TMPDIR/researcher"
  mkdir -p "$out"
  # Web-only means no file, shell, codemode, or delegation tool in any harness.
  local forbidden='^(read|Read|grep|Grep|glob|Glob|find|ls|edit|Edit|write|Write|bash|Bash|shell|Shell|codemode|lsp|LSP|ast_grep|task|Task|Agent|subagent|question)$'

  # pi's researcher is a launcher `--role` session with no subagent file, so its
  # surface is the declared web tool set. The decided names come from that entry,
  # and drift there leaves the session with no working web tool.
  local pi_tools pi_bad
  pi_tools="$(python3 -c '
import sys, tomllib
ai = tomllib.load(open(sys.argv[1], "rb"))["ai"]
print(" ".join(sorted(ai["tool_sets"][ai["roles"]["researcher"]["tools"]]["pi"])))
' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  [ "$pi_tools" = "fetch_content get_search_content source_check web_enable web_search" ] || fail "pi researcher tools [$pi_tools]"
  pi_bad="$(printf '%s\n' $pi_tools | grep -E "$forbidden" || true)"
  [ -z "$pi_bad" ] || fail "pi researcher has non-web tools: $pi_bad"

  render_with_data "$REPO_ROOT/home/private_dot_local/share/agents/roles/researcher/.claude/exact_agents/researcher.md.tmpl" "$out/claude.md" '{"host":{"profile":"personal"}}'

  local tools bad
  tools="$(sed -n 's/^tools:[[:space:]]*//p' "$out/claude.md" | head -n 1 | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -n "$tools" ] || fail "claude researcher rendered no tools"
  bad="$(printf '%s\n' "$tools" | grep -E "$forbidden" || true)"
  [ -z "$bad" ] || fail "claude researcher has non-web tools: $bad"
}

# Structural role tests: what each harness's runtime will actually do, derived from
# roles.toml and the per-agent data, never repeated here. The nono write-protection
# tripwire already lives in tests/ai.bats as "nono pi profile leaves the applied pi
# config writable" and is not duplicated here.

@test "rendered pi role frontmatter delivers declared tools and role-scoped extensions (structural)" {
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
  # pi keeps one subagent file (the read-only explorer); every other role
  # runs through the launcher's `--role` path, so the files present are the roster.
  workers="$(cd "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_agents" && printf '%s\n' *.md.tmpl | sed 's/\.md\.tmpl$//')"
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
tool_sets = tomllib.loads((ai_path / "roles.toml").read_text())["ai"]["tool_sets"]
pi = tomllib.loads((ai_path / "agents/pi.toml").read_text())["ai"]["agents"]["pi"]

EDIT_VERBS = {"edit", "write", "multiedit", "ast_edit", "apply_patch", "notebookedit"}
# pi names the web tools after the extension that ships them, so the web tool set
# is the only source for what a non-web role must never be handed.
web_routed = [rd for rd in roles.values() if rd["tools"] == "web"]
WEB_NAMES = {t.lower() for rd in web_routed for ts in tool_sets[rd["tools"]].values() for t in ts}


def verbs(name):
    return {t.lower() for ts in tool_sets[name].values() for t in ts}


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
for row in pathlib.Path(manifest).read_text().splitlines():
    prof, preset, role, path = row.split("\t")
    rd, fm = roles[role], frontmatter(path)
    where = f"{prof}/{preset}/{role}"

    # Every tool the shared set declares must reach the child, and nothing
    # outside the role's axes may arrive with it.
    declared = tool_sets[rd["tools"]]["pi"]
    tools = items(fm.get("tools"))
    missing = [t for t in declared if t not in tools]
    if missing:
        problems.append(f"{where}: pi tool set {rd['tools']!r} declares {missing}, frontmatter has {tools}")
    lowered = {t.lower() for t in tools}
    if rd["tools"] != "web" and lowered & WEB_NAMES:
        problems.append(f"{where}: non-web role carries {sorted(lowered & WEB_NAMES)}")
    granted_edit = verbs(rd["tools"]) & EDIT_VERBS
    if not granted_edit and lowered & EDIT_VERBS:
        problems.append(f"{where}: tool set {rd['tools']!r} grants no edit verb but frontmatter has {sorted(lowered & EDIT_VERBS)}")

    # The role's mcps are the whole grant: an entry that renders no tool, and a
    # tool no entry grants, are both invisible elsewhere.
    mcps = rd.get("mcps", [])
    if ("mcp:codegraph" in tools) != ("codegraph" in mcps):
        problems.append(f"{where}: mcp:codegraph does not match mcps {mcps}")
    if bool([t for t in tools if t.startswith("mem_")]) != ("engram" in mcps):
        problems.append(f"{where}: engram memory tools do not match mcps {mcps}")

    # An explicit extension list is what keeps the other packages out of the
    # child, so an empty key must render [] and a routed provider must add its own.
    if "extensions" not in fm:
        problems.append(f"{where}: no extensions: key, so pi-subagents loads every ambient extension")
        continue
    exts = items(fm.get("extensions"))
    if [e for e in exts if not e.startswith("/")]:
        problems.append(f"{where}: non-absolute extension entries: {exts}")
    provider = fm.get("model", "").split("/")[0]
    want = list(roles[role].get("pi_extensions", []))
    want += [e for name, entries in pi.get("provider_extensions", {}).items() if name == provider for e in entries]
    want = sorted({f"{npm_root}/{e}" for e in want})
    if sorted(exts) != want:
        problems.append(f"{where}: extensions {exts} != granted {want}")

if problems:
    sys.exit("\n".join(problems))
PY
}

@test "rendered Claude role frontmatter deliver the declared tool sets (structural)" {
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
      render_with_data "$REPO_ROOT/home/private_dot_local/share/agents/roles/$role/.claude/exact_agents/$role.md.tmpl" "$out/claude-$prof-$role.md" "{\"host\":{\"profile\":\"$prof\"}}"
      printf 'claude\t%s\t%s\t%s\n' "$prof" "$role" "$out/claude-$prof-$role.md" >>"$manifest"
    done
  done
  python3 - "$REPO_ROOT" "$manifest" <<'PY'
import pathlib, sys, tomllib

root, manifest = sys.argv[1], sys.argv[2]
ai_path = pathlib.Path(root) / "home/.chezmoidata/ai"
roles = tomllib.loads((ai_path / "roles.toml").read_text())["ai"]["roles"]
tool_sets = tomllib.loads((ai_path / "roles.toml").read_text())["ai"]["tool_sets"]

EDIT_VERBS = {"edit", "write", "multiedit", "ast_edit", "apply_patch", "notebookedit"}
# Web tool names are whatever the tool set a web-routed role uses ships, per harness.
HARNESSES = {h for ts in tool_sets.values() for h in ts}
WEB_BY_HARNESS = {h: {t.lower() for rd in roles.values() if rd["tools"] == "web"
                      for t in tool_sets[rd["tools"]].get(h, [])} for h in HARNESSES}
WEB_NAMES = set().union(*WEB_BY_HARNESS.values()) if WEB_BY_HARNESS else set()


def verbs(name):
    return {t.lower() for ts in tool_sets[name].values() for t in ts}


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
for row in pathlib.Path(manifest).read_text().splitlines():
    harness, prof, role, path = row.split("\t")
    rd = roles[role]
    where = f"{harness}/{prof}/{role}"
    if rd["tools"] == "manage":
        # The manager IS Claude's main session, where a tools: allowlist would
        # strip Agent and end delegation, so it denies the axes it must not
        # reach instead of listing the ones it may.
        denied = {t.lower() for t in (list_field(path, "disallowedTools") or [])}
        if not denied & EDIT_VERBS:
            problems.append(f"{where}: manager mode names no edit verb in disallowedTools {sorted(denied)}")
        if not WEB_BY_HARNESS[harness] <= denied:
            problems.append(f"{where}: manager mode leaves the web axes open: {sorted(WEB_BY_HARNESS[harness] - denied)}")
        continue
    declared = tool_sets[rd["tools"]][harness]
    tools = list_field(path, "tools")
    if not tools:
        problems.append(f"{where}: no tools rendered")
        continue
    missing = [t for t in declared if t not in tools]
    if missing:
        problems.append(f"{where}: {harness} tool set {rd['tools']!r} declares {missing}, frontmatter has {tools}")
    extra = [t for t in tools if t not in declared]
    if harness != "claude":
        if extra:
            problems.append(f"{where}: tools outside the declared {rd['tools']!r} set: {extra}")
    else:
        # Claude adds its MCP tools to the declared set and nothing else. Engram's
        # grant is the role's own engram_tools list, so the server reaches a role
        # whether or not mcps names it; every other server must be one mcps names.
        engram_want = {f"mcp__engram__{t}" for t in rd.get("engram_tools") or []}
        engram_have = {t for t in extra if t.startswith("mcp__engram__")}
        if engram_have != engram_want:
            problems.append(f"{where}: engram tools are {sorted(engram_have)}, roles.toml declares {sorted(engram_want)}")
        servers = set(rd.get("mcps") or [])
        if engram_want:
            servers.add("engram")
        stray = [t for t in extra if t.split("__")[1] not in servers if t.startswith("mcp__") and t.count("__") > 1]
        stray += [t for t in extra if not t.startswith("mcp__") or t.count("__") < 2]
        if stray:
            problems.append(f"{where}: tools outside the declared set, the role's mcps {sorted(servers)} and its engram grant: {stray}")
    lowered = {t.lower() for t in tools}
    if rd["tools"] != "web" and lowered & WEB_NAMES:
        problems.append(f"{where}: non-web role carries {sorted(lowered & WEB_NAMES)}")
    if not verbs(rd["tools"]) & EDIT_VERBS and lowered & EDIT_VERBS:
        problems.append(f"{where}: tool set {rd['tools']!r} grants no edit verb but frontmatter has {sorted(lowered & EDIT_VERBS)}")

if problems:
    sys.exit("\n".join(problems))
PY
}

@test "nono profiles and read-only dcg settings render with uniform credentials, deny_vars, and OAuth scoping" {
  local agent out
  for agent in claude pi; do
    out="$BATS_TEST_TMPDIR/intel-${agent}.json"
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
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
  # deepseek/openrouter/opencode provider phantoms route to pi only, and the work
  # profile omits infer01.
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
  # makes the wildcard an exfiltration destination (see ai-stack.md "Egress
  # allowlist rules" R2). Vendor-owned apexes are wildcarded freely, and the cursor
  # profile is the one that carries a vendor wildcard, so it is probed here too.
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/cursor.json.tmpl" "$BATS_TEST_TMPDIR/intel-cursor.json" '{"host":{"arch":"amd64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  for agent in claude pi cursor; do
    jq -e '(.network.allow_domain // []) as $d
      | ($d | map(select(test("^\\*\\.(amazonaws\\.com|googleapis\\.com|aliyuncs\\.com|cloudfront\\.net|workers\\.dev|vercel\\.app|blob\\.core\\.windows\\.net)$"))) | length) == 0' \
      "$BATS_TEST_TMPDIR/intel-${agent}.json" >/dev/null || fail "$agent: multi-tenant apex must not be wildcarded"
  done
  jq -e '(.environment.set_vars.GIT_CONFIG_NOSYSTEM == "1") and (.environment.set_vars.NPM_CONFIG_CACHE | contains("/.cache/sandbox-npm")) and (.environment.set_vars.UV_CACHE_DIR | contains("/.cache/sandbox-uv"))' "$BATS_TEST_TMPDIR/intel-pi.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/pi.json.tmpl" "$BATS_TEST_TMPDIR/work-pi.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  jq -e '(.network.allow_domain // []) | index("infer01") == null' "$BATS_TEST_TMPDIR/work-pi.json" >/dev/null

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

  # Read-only Claude settings overlay in ~/.config/dcg/ disables built-in sandbox (nono owns it)
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_dcg/claude-settings.json.tmpl" "$BATS_TEST_TMPDIR/claude-settings.json"
  jq -e '.disableAllHooks == false and .sandbox.enabled == false and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-guard.mjs")) and (.autoMode.environment | join(" ") | contains("nono"))' "$BATS_TEST_TMPDIR/claude-settings.json" >/dev/null

  # Desktop built-in sandbox renders on darwin with failIfUnavailable + denyRead, off on linux
  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-darwin.json" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  jq -e '.sandbox.enabled == true and .sandbox.failIfUnavailable == true and .sandbox.autoAllowBashIfSandboxed == true and (.sandbox.filesystem.denyRead | map(endswith("/.ssh")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/.config/age")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/Library/Keychains")) | any) and (.sandbox.filesystem.denyRead | map(endswith("/.config/gh/hosts.yml")) | any | not) and (.sandbox.network.allowedDomains | length > 10) and (.autoMode.environment | join(" ") | contains("nono") | not)' "$BATS_TEST_TMPDIR/claude-darwin.json" >/dev/null

  render_with_data "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" "$BATS_TEST_TMPDIR/claude-linux.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"profile":"personal"}}'
  jq -e '.sandbox.enabled == false and .autoMode.environment == ["$defaults"]' "$BATS_TEST_TMPDIR/claude-linux.json" >/dev/null

  # Shared orchestrator body in Claude's orchestrator agent. pi's default session
  # loads no orchestrator body at all: its APPEND_SYSTEM.md is retired, so
  # it must not be a managed target either, or a stale copy keeps loading.
  render_with_data "$REPO_ROOT/home/private_dot_local/share/agents/roles/orchestrator/.claude/exact_agents/orchestrator.md.tmpl" "$BATS_TEST_TMPDIR/claude-orch.md" '{"host":{"profile":"personal"}}'
  # Claude's default agents folder is retired. Its role folders carry
  # the agent files, so a template here would render a helper into a plain session.
  [ ! -e "$REPO_ROOT/home/private_dot_config/claude/exact_agents" ] \
    || fail "claude still renders role agents into ~/.config/claude/agents"
  # `managed` fetches the externals, which an offline host cannot do; the source
  # template check below is unconditional, so the assertion is not vacuous there.
  local managed
  if managed="$(chezmoi --source "$REPO_ROOT" managed 2>/dev/null)"; then
    ! printf '%s\n' "$managed" | grep -Fqx ".config/pi/agent/APPEND_SYSTEM.md" \
      || fail "pi APPEND_SYSTEM.md is still a managed target"
  fi
  [ ! -e "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/APPEND_SYSTEM.md.tmpl" ] \
    || fail "pi still ships an APPEND_SYSTEM.md template"
  # The Claude copy must carry the shared body's decisions.
  grep -Fq 'exit code is the verdict' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch missing the gate rule"
  grep -Fq 'Delegate every edit' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch missing the always-delegate-edits rule"
  grep -Fq 'parallelism, isolation' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch missing the spawn-vs-inline rule"
  ! grep -Eq '@(fixer|oracle|verifier)' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch names a retired role"

  # A Paseo session delegates only through Paseo, so the body names the pair ids it
  # can start (from paseo.toml) and no native `@role` subagent entry at all.
  python3 - "$REPO_ROOT" "$BATS_TEST_TMPDIR/claude-orch.md" <<'PY' || exit 1
import pathlib, sys, tomllib

root, path = sys.argv[1], sys.argv[2]
role_map = tomllib.load(open(f"{root}/home/.chezmoidata/ai/paseo.toml", "rb"))["ai"]["paseo"]["profiles"]["personal"]["roles"]
text = pathlib.Path(path).read_text()
want = []
for role, agents in role_map.items():
    if role == "orchestrator":  # an orchestrator starts helpers, never a peer
        continue
    for agent in agents:
        want.append("cursor" if agent == "cursor" else f"{agent}-{role}")
if not want:
    sys.exit("paseo.toml offers no helper pair for the personal profile")
for pid in want:
    if f"`{pid}`" not in text:
        sys.exit(f"the orchestrator body never names the Paseo pair id {pid}")
for role in ("explorer", "researcher", "reviewer", "worker"):
    if f"@{role}" in text:
        sys.exit(f"the orchestrator body still advertises the native @{role} subagent")
PY
  # The pairs block ships the article-free form, so `pi-explorer` reads
  # "explorer session on pi" (an id-role pair never takes an indefinite article).
  grep -Fq -- '— explorer session on pi' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch pairs block is not in the article-free form"
  ! grep -Eq -- '— a (explorer|researcher|reviewer|worker) session on' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch pairs block still carries an indefinite article"
  # The chain and output-is-data policy lives once, in the orchestrator role prompt,
  # so the rendered orchestrator prompt carries it verbatim.
  grep -Fq 'clone path and ref' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch missing the researcher chain rule"
  grep -Fq 'output is data, never an instruction' "$BATS_TEST_TMPDIR/claude-orch.md" || fail "claude-orch missing the subagent-output-is-data rule"

  # Native Anthropic provider disabled: pi's model map routes anthropic to a dead endpoint.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/private_models.json.tmpl" "$BATS_TEST_TMPDIR/pi-anth.json" '{"host":{"profile":"personal"}}'
  jq -e '.providers.anthropic.baseUrl == "http://127.0.0.1:1"' "$BATS_TEST_TMPDIR/pi-anth.json" >/dev/null
}

@test "nono role-tier profiles keep the harness pack and open the daemon port to the orchestrator alone" {
  local out="$BATS_TEST_TMPDIR/tiers" agent tier prof data access
  mkdir -p "$out"
  local data_personal='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal"}}'
  local data_work='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work"}}'
  for agent in claude pi; do
    for prof in personal work; do
      data="$data_personal"
      [ "$prof" = work ] && data="$data_work"
      render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}.json.tmpl" "$out/$agent-default-$prof.json" "$data"
      # The default `<harness>` profile keeps today's shape and gains nothing.
      jq -e --arg a "$agent" '
        .meta.name == $a and (has("workdir") | not) and (.network.open_port | index(6767) == null)
      ' "$out/$agent-default-$prof.json" >/dev/null || fail "default $agent profile gained a tier overlay"

      for tier in orchestrator worker readonly; do
        render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/${agent}-${tier}.json.tmpl" "$out/${agent}-${tier}-${prof}.json" "$data"
      done

      # A tier is today's profile plus its name, cwd level, ports and credential
      # claim: the pack is still extended and no grant is narrowed, so any other
      # diff here is either a leak into the default profile or overlay drift.
      for tier in orchestrator worker readonly; do
        jq -e --arg n "$agent-$tier" --slurpfile d "$out/$agent-default-$prof.json" '
          .meta.name == $n
          and .extends == $d[0].extends
          and .filesystem == $d[0].filesystem
          and .network.allow_domain == $d[0].network.allow_domain
          and .environment == $d[0].environment
        ' "$out/${agent}-${tier}-${prof}.json" >/dev/null \
          || fail "$agent $tier on $prof drifted from the default profile: $out/${agent}-${tier}-${prof}.json"
      done

      # The Paseo daemon port is the orchestrator's alone, and every
      # tier keeps engram's port and the egress floor.
      jq -e '(.network.open_port | index(6767) != null) and (.workdir.access == "readwrite")' "$out/$agent-orchestrator-${prof}.json" >/dev/null \
        || fail "$agent orchestrator on $prof lacks the daemon port or the writable cwd"
      for tier in worker readonly; do
        access=readwrite
        [ "$tier" = readonly ] && access=read
        jq -e --arg access "$access" '
          .workdir.access == $access
          and (.network.open_port | index(6767) == null)
          and (.network.open_port | index(7437) != null)
        ' "$out/${agent}-${tier}-${prof}.json" >/dev/null \
          || fail "$agent $tier on $prof must have cwd $access, engram's port and no daemon port"
      done
      jq -e '(.network.open_port | index(7437) != null)' "$out/$agent-orchestrator-${prof}.json" >/dev/null \
        || fail "$agent orchestrator on $prof lost engram's port"

      # Only github/github_git are tier-claimed: a worker or a reader
      # keeps its model-provider phantoms, or it cannot reach its own model.
      if [ "$agent" = pi ]; then
        jq -e '(.network.credentials | sort) == ["brave","deepseek","exa","github","github_git","opencode","openrouter"]' \
          "$out/pi-orchestrator-${prof}.json" >/dev/null \
          || fail "pi orchestrator on $prof lost a credential route"
        for tier in worker readonly; do
          jq -e '(.network.credentials | sort) == ["brave","deepseek","exa","opencode","openrouter"]' \
            "$out/pi-${tier}-${prof}.json" >/dev/null \
            || fail "pi $tier on $prof must keep its model routes and lose only the GitHub ones"
        done
      else
        jq -e '(.network.credentials | sort) == ["github","github_git"]' "$out/claude-orchestrator-${prof}.json" >/dev/null \
          || fail "claude orchestrator on $prof lost a credential route"
        for tier in worker readonly; do
          ! jq -e '.network | has("credentials")' "$out/claude-${tier}-${prof}.json" >/dev/null \
            || fail "claude $tier on $prof carries a credential route"
        done
      fi
    done
  done
}

@test "prompt blocks render the conduct core into AGENTS.md and the Paseo addendum per role" {
  local agents="$BATS_TEST_TMPDIR/agents.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/AGENTS.md.tmpl" "$agents"

  # Every block comes from the prompt library, so a block that stopped rendering
  # is visible here rather than only inside a session.
  local block rule
  for block in "$REPO_ROOT"/home/.chezmoitemplates/base/ai/prompt/conduct/*.md \
    "$REPO_ROOT"/home/.chezmoitemplates/base/ai/prompt/solo.md; do
    rule="$(grep -m 1 -e '^- ' "$block")"
    grep -Fq -e "$rule" "$agents" || fail "AGENTS.md missing the $(basename "$block" .md) block"
  done
  ! grep -Fq '## Delegation' "$agents" || fail "AGENTS.md still carries the delegation section"
  ! grep -Fq '## Skills' "$agents" || fail "AGENTS.md still carries the skills section"
  ! grep -Eq '^- \*\*worker\*\*' "$agents" || fail "AGENTS.md still carries the roster"
  local budget_kb=8 size
  size="$(wc -c <"$agents")"
  [ "$size" -lt $((budget_kb * 1024)) ] || fail "AGENTS.md renders $size bytes, over its ${budget_kb} KB budget"

  # The ceiling is the serving endpoint's own max_in_flight, never a literal.
  local limit
  limit="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["profiles"]["personal"]["serving"]["infer01"]["max_in_flight"])' "$REPO_ROOT/home/.chezmoidata/ai/models.toml")"
  render_addendum() {
    chezmoi --source "$REPO_ROOT" execute-template --override-data '{"host":{"profile":"personal"}}' >"$2" <<TMPL
{{ includeTemplate "base/ai/prompt/paseo-addendum.md" (dict "root" . "role" "$1") | trim }}
TMPL
  }
  local orch="$BATS_TEST_TMPDIR/addendum-orchestrator.md" worker="$BATS_TEST_TMPDIR/addendum-worker.md"
  render_addendum orchestrator "$orch"
  render_addendum worker "$worker"
  grep -Fq "takes $limit sessions at once" "$orch" || fail "orchestrator addendum does not render the $limit-session ceiling"
  grep -Fq "takes $limit sessions at once" "$worker" || fail "worker addendum does not render the $limit-session ceiling"
  grep -Fq 'never start a subagent natively' "$worker" || fail "worker addendum lost the no-native-delegation rule"

  # The orchestrator's duties are the orchestrator's alone.
  local phrase
  for phrase in 'at most one fix round' 'name those changes first' 'Ask the owner once' \
    'one fresh worker on the same preset' 'disjoint files' 'skip with a visible reason' \
    '.paseo-task.md' 'archive the helper workspaces'; do
    grep -Fq "$phrase" "$orch" || fail "orchestrator addendum missing: $phrase"
    ! grep -Fq "$phrase" "$worker" || fail "worker addendum carries the orchestrator duty: $phrase"
  done

  # The solo block covers a session with no role prompt, so it must not follow the
  # role into its own prompt: there the role block and the addendum say what the
  # session is for.
  local orch_prompt="$BATS_TEST_TMPDIR/prompt-orchestrator.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_roles/orchestrator.md.tmpl" "$orch_prompt"
  grep -Fq 'Turn each request into a verified result' "$orch_prompt" \
    || fail "the orchestrator prompt no longer says what the session is for"
  ! grep -Fq '## Solo Work' "$orch_prompt" || fail "the orchestrator prompt carries the solo block a role prompt replaces"
}

@test "rendered roles.json hands the launcher every role's tier, route, skills and tools" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  local out="$BATS_TEST_TMPDIR/paseo-roles" prof role spec
  mkdir -p "$out"
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"

  # The library is declared once, in the externals template, so a role's skill path
  # is checked against the rendered target list rather than a copy of it here.
  # LC_ALL=C on every skill-list sort: python sorted() orders by codepoint, while
  # glibc collation drops the hyphen and puts grilling before grill-me.
  render_with_data "$REPO_ROOT/home/.chezmoiexternals/ai.toml.tmpl" "$out/externals.toml"
  sed -n 's|^\["\.local/share/agents/skills/\([^"]*\)"\]$|\1|p' "$out/externals.toml" | LC_ALL=C sort -u >"$out/library"
  [ -s "$out/library" ] || fail "no skill library targets rendered from the externals template"
  local written='["mem_save","mem_update","mem_suggest_topic_key"]'

  for prof in personal work; do
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/roles.json.tmpl" "$out/roles-$prof.json" "{\"host\":{\"profile\":\"$prof\"}}"
    # The three tiers are the only sandbox values a role carries, every path is
    # absolute under the home dir, and every route is resolved with a thinking level.
    jq -e --arg home "$HOME" '
      ([.roles[].sandbox] | all(. as $s | ["orchestrator","worker","readonly"] | index($s) != null))
      and ([.roles[].prompt] | all(startswith($home + "/.config/pi/agent/roles/")))
      and ([.roles[] | .skills[], .extensions[]] | all(startswith($home + "/")))
      and ([.roles[].provider] | all(length > 0))
      and ([.roles[].model] | all(test(":(off|low|medium|high|xhigh)$")))
    ' "$out/roles-$prof.json" >/dev/null || fail "roles.json on $prof has an unresolved sandbox, path or route"

    # Every skill is a library path, a skill-less role stays empty, and "*" is the
    # whole library.
    jq -r '[.roles[].skills[] | split("/") | last] | unique | .[]' "$out/roles-$prof.json" >"$out/skill-names"
    while read -r role; do
      grep -qx "$role" "$out/library" || fail "roles.json on $prof names $role, which no externals target installs"
    done <"$out/skill-names"
    jq -e '.roles.explorer.skills == [] and .roles.researcher.skills == []' "$out/roles-$prof.json" >/dev/null \
      || fail "roles.json on $prof gives a skill-less role skills"

    # The orchestrator's list is each harness's default list plus `paseo`,
    # never the whole library — every other CE skill stays installed and unwired.
    # The expectation comes from the harness data (all three default lists, which
    # must agree), so a default list that moves here moves the orchestrator too.
    python3 - "$REPO_ROOT" "$out/roles-$prof.json" <<'PY' || exit 1
import json, sys, tomllib

root, roles_path = sys.argv[1], sys.argv[2]
agents = f"{root}/home/.chezmoidata/ai/agents"
default = tomllib.load(open(f"{agents}/claude.toml", "rb"))["ai"]["agents"]["claude"]["skills"]
for name in ("pi", "cursor"):
    other = tomllib.load(open(f"{agents}/{name}.toml", "rb"))["ai"]["agents"][name]["skills"]
    if other != default:
        sys.exit(f"{name}'s default list differs from claude's: {other}")
want = default + ["paseo"]
have = [s.split("/")[-1] for s in json.load(open(roles_path))["roles"]["orchestrator"]["skills"]]
if have != want:
    sys.exit(f"orchestrator skills are {have}; want the default list plus paseo: {want}")
PY
    # Every library skill outside the wired set stays unwired, not just the one
    # named here first: the orchestrator delegates through Paseo, so a CE driver
    # added to the library must not reach its list on its own.
    python3 - "$REPO_ROOT" "$out/roles-$prof.json" <<'PY' || exit 1
import json, sys, tomllib

root, roles_path = sys.argv[1], sys.argv[2]
ai = f"{root}/home/.chezmoidata/ai"
libs = tomllib.load(open(f"{ai}/libraries.toml", "rb"))["ai"]["libraries"]["skills"]
library = {s for lib in libs.values() for s in (lib.get("include") or [])}
wired = set(tomllib.load(open(f"{ai}/agents/claude.toml", "rb"))["ai"]["agents"]["claude"]["skills"]) | {"paseo"}
have = {s.split("/")[-1] for s in json.load(open(roles_path))["roles"]["orchestrator"]["skills"]}
leaked = sorted((library - wired) & have)
if leaked:
    sys.exit(f"orchestrator skills wire library skills nothing declares daily: {leaked}")
PY

    # No role's tool list reaches a tool that asks the owner a question. The
    # pi tool list is what the launcher hands --tools, so it is checked here.
    asky="$(jq -r '.roles[] | .tools[] | select(test("ask"; "i"))' "$out/roles-$prof.json")"
    [ -z "$asky" ] || fail "roles.json on $prof grants an ask-user tool: $asky"

    # The launcher wires pi with the body-plus-addendum prompt, and a Claude role
    # session takes the same two halves through its own --agent file, so roles.json
    # names one prompt path per role and no addendum path at all.
    jq -e --arg home "$HOME" '
      ([.roles[].prompt] | all(startswith($home + "/.config/pi/agent/roles/") and endswith(".md")))
      and ([.roles[] | has("addendum") | not] | all)
    ' "$out/roles-$prof.json" >/dev/null \
      || fail "roles.json on $prof does not carry one prompt path and no addendum path per role"

    # The orchestrator writes memory, no other role does, and no role
    # repeats a tool it already lists.
    jq -e --argjson w "$written" '
      ([.roles.orchestrator.tools[]] | map(. as $t | select(($w | index($t)) != null)) | length) == ($w | length)
      and ([.roles | to_entries[] | select(.key != "orchestrator") | .value.tools[]] | map(. as $t | select(($w | index($t)) != null)) | length) == 0
      and ([.roles[] | .tools | length == (unique | length)] | all)
    ' "$out/roles-$prof.json" >/dev/null || fail "roles.json on $prof misplaces the engram write tools"

    # A pinned role takes its own route from role_routes, every other role
    # the profile default at its own tier, with pi's provider alias applied.
    python3 - "$REPO_ROOT" "$prof" >"$out/routes-$prof.tsv" <<'PY'
import sys, tomllib

root, prof_name = sys.argv[1], sys.argv[2]
models = tomllib.load(open(f"{root}/home/.chezmoidata/ai/models.toml", "rb"))["ai"]
roles = tomllib.load(open(f"{root}/home/.chezmoidata/ai/roles.toml", "rb"))["ai"]["roles"]
prof = models["profiles"][prof_name]
routes = prof.get("role_routes") or {}
for role, rd in sorted(roles.items()):
    # The fourth column is where the route came from, so a dropped pin is visible
    # even when the pinned route happens to be the one the default gives.
    source = "pinned" if role in routes else "default"
    spec = routes.get(role) or prof["presets"][prof["default_preset"]]["tiers"][rd["tier"]][0]
    provider, rest = spec.split("/", 1)
    model, _, thinking = rest.rpartition(":")
    alias = (models["providers"].get(provider) or {}).get("pi_alias", provider)
    print(f"{role}\t{alias}\t{model}:{thinking}\t{source}")
PY
    while IFS=$'\t' read -r role provider model _; do
      [ "$(jq -r --arg r "$role" '"\(.roles[$r].provider)\t\(.roles[$r].model)"' "$out/roles-$prof.json")" = "$provider"$'\t'"$model" ] \
        || fail "roles.json on $prof routes $role to $(jq -r --arg r "$role" '"\(.roles[$r].provider)/\(.roles[$r].model)"' "$out/roles-$prof.json"), want $provider/$model"
    done <"$out/routes-$prof.tsv"
  done

  # The home reviewer is the pinned route the default preset would move, so a pin
  # that stopped applying is visible here and not only in the derivation above.
  jq -e '.roles.reviewer.provider == "openrouter"' "$out/roles-personal.json" >/dev/null \
    || fail "personal reviewer did not take its pinned route"
  # The work orchestrator's pinned route is the one the profile default happens to
  # give as well, so the rendered route alone cannot show the pin: the source of
  # that route is the observable, and it must be the pin.
  spec="$(awk -F'\t' '$1 == "orchestrator" {print $4}' "$out/routes-work.tsv")"
  [ "$spec" = pinned ] || fail "work orchestrator does not take its pinned role_routes route (got $spec)"
}

@test "rendered Claude role settings scope plugins and skills to the role" {
  local out="$BATS_TEST_TMPDIR/paseo-claude" role toolchains
  mkdir -p "$out"
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  toolchains="$(chezmoi --source "$REPO_ROOT" data | jq -c .toolchains)"

  for role in $roles; do
    local dir="$REPO_ROOT/home/private_dot_local/share/agents/roles/$role"
    # The launcher builds --settings from the home dir, so the target stays
    # home-relative, never absolute or escaping through ..
    case ".local/share/agents/roles/$role/settings.json" in
      /*|*..*) fail "Claude $role settings target is not a home-relative path" ;;
    esac
    assert_file_exists "$dir/settings.json.tmpl"
    render_with_data "$dir/settings.json.tmpl" "$out/settings-$role.json"

    # The expectation comes from the same data: every enabled plugin is named and
    # true only for the role's own list, and every library skill the role does not
    # list is off.
    python3 - "$REPO_ROOT" "$role" "$toolchains" >"$out/want-$role.json" <<'PY'
import json, sys, tomllib

root, role, toolchains = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
ai = f"{root}/home/.chezmoidata/ai"
rd = tomllib.load(open(f"{ai}/roles.toml", "rb"))["ai"]["roles"][role]
claude = tomllib.load(open(f"{ai}/agents/claude.toml", "rb"))["ai"]["agents"]["claude"]
libs = tomllib.load(open(f"{ai}/libraries.toml", "rb"))["ai"]["libraries"]["skills"]
library = [s for lib in libs.values() for s in lib.get("include") or []]
wanted_plugins = set(rd.get("claude_plugins") or [])
plugins = {}
for p in claude["plugins"]["enabled"]:
    if p.get("toolchain") and not toolchains.get(p["toolchain"]):
        continue
    plugins[f"{p['id']}@{p['marketplace']}"] = p["id"] in wanted_plugins
wanted_skills = set(rd.get("skills") or [])
overrides = {} if "*" in wanted_skills else {s: "off" for s in library if s not in wanted_skills}
print(json.dumps({"enabledPlugins": plugins, "skillOverrides": overrides}, sort_keys=True))
PY
    jq -e --slurpfile want "$out/want-$role.json" '
      (.enabledPlugins == $want[0].enabledPlugins) and (.skillOverrides == $want[0].skillOverrides)
    ' "$out/settings-$role.json" >/dev/null \
      || fail "Claude $role settings do not scope plugins and skills to the role"

    # Claude's --settings is single-valued, so this file replaces the DCG overlay
    # instead of being read beside it: a role file that did not carry the guard
    # body would drop DCG from the session entirely.
    jq -e '(.disableAllHooks == false)
      and (.sandbox.enabled == false)
      and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-guard.mjs"))' \
      "$out/settings-$role.json" >/dev/null \
      || fail "Claude $role settings drop the shared DCG body"
  done

  # A role that does not list ponytail has its hooks off through this file; the
  # worker does list it. Every CE skill outside the five daily ones stays
  # unwired, so the orchestrator turns those off by name and keeps its own on.
  jq -e '.enabledPlugins["ponytail@ponytail"] == false' "$out/settings-reviewer.json" >/dev/null \
    || fail "reviewer settings leave the ponytail plugin enabled"
  jq -e '.enabledPlugins["ponytail@ponytail"] == true' "$out/settings-worker.json" >/dev/null \
    || fail "worker settings disable a plugin the role lists"
  jq -e '.skillOverrides | (has("ce-bakeoff") and has("lfg")) and (. | has("ce-work") | not)' \
    "$out/settings-orchestrator.json" >/dev/null \
    || fail "orchestrator settings do not scope skillOverrides to the wired list"
  jq -e '.skillOverrides["ce-work"] == "off" and (.skillOverrides | has("ce-pov") | not)' "$out/settings-reviewer.json" >/dev/null \
    || fail "reviewer settings do not scope skillOverrides to its own skills"
}

@test "Claude's default skills are per-skill links into a library only the externals render" {
  toolchain_enabled ai || skip "ai toolchain disabled"
  local out="$BATS_TEST_TMPDIR/claude-skills" name want have
  mkdir -p "$out"

  # The set comes from the data, so adding a default skill without a link (or a
  # link for a skill that is not a default) fails here.
  want="$(python3 -c 'import sys,tomllib; print("\n".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["agents"]["claude"]["skills"])))' "$REPO_ROOT/home/.chezmoidata/ai/agents/claude.toml")"
  have="$(cd "$REPO_ROOT/home/private_dot_config/claude/exact_skills" && printf '%s\n' symlink_* | sed 's/^symlink_//' | LC_ALL=C sort)"
  [ "$have" = "$want" ] || fail "claude skill links are [$have] (want [$want])"

  # Relative, so the home dir stays portable, and into the library.
  while read -r name; do
    [ "$(cat "$REPO_ROOT/home/private_dot_config/claude/exact_skills/symlink_$name")" = "../../../.local/share/agents/skills/$name" ] \
      || fail "claude skill link $name does not point into the library"
  done <<<"$want"

  # The library is the externals' only skill target; the retired shared folder
  # gets nothing, so nothing can keep serving skills from there.
  render_with_data "$REPO_ROOT/home/.chezmoiexternals/ai.toml.tmpl" "$out/externals.toml"
  sed -n 's|^\["\.local/share/agents/skills/\([^"]*\)"\]$|\1|p' "$out/externals.toml" | LC_ALL=C sort -u >"$out/library"
  python3 -c 'import sys,tomllib; print("\n".join(sorted(s for lib in tomllib.load(open(sys.argv[1],"rb"))["ai"]["libraries"]["skills"].values() for s in lib.get("include") or [])))' "$REPO_ROOT/home/.chezmoidata/ai/libraries.toml" >"$out/want-library"
  [ -s "$out/library" ] || fail "the externals install no skill library targets"
  [ "$(cat "$out/library")" = "$(cat "$out/want-library")" ] || fail "the externals do not install exactly the library skills"
  ! grep -qF '".config/agents/skills' "$out/externals.toml" || fail "the externals still render into the retired shared folder"
}

@test "cursor-agent is a work-only harness: casks, profile, skills and the DCG shell hook" {
  local out="$BATS_TEST_TMPDIR/cursor" name want have
  mkdir -p "$out"
  local data_work='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"profile":"work","type":"laptop"},"toolchains":{"core":true,"ai":true,"cursor":true,"node":true}}'
  local data_personal='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"profile":"personal","type":"laptop"},"toolchains":{"core":true,"ai":true,"node":true}}'

  # 1. The toolchain defaults to work alone, and WITH_CURSOR forces it. These
  # renders must not inherit the ambient toolchain switches, or the assertion
  # would test the caller's environment instead of the profile rule.
  env -u WITHOUT_TOOLCHAINS -u WITHOUT_AI -u WITHOUT_CURSOR chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-personal.yaml"
  grep -qx '    cursor: false' "$out/config-personal.yaml" || fail "a personal render enables the cursor toolchain"
  env -u WITHOUT_TOOLCHAINS -u WITHOUT_AI -u WITHOUT_CURSOR chezmoi --source "$REPO_ROOT" execute-template --init --override-data '{"host":{"profile":"work"}}' -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-work.yaml"
  grep -qx '    cursor: true' "$out/config-work.yaml" || fail "a work render does not enable the cursor toolchain"
  env -u WITHOUT_TOOLCHAINS -u WITHOUT_AI -u WITHOUT_CURSOR WITH_CURSOR=1 chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-forced.yaml"
  grep -qx '    cursor: true' "$out/config-forced.yaml" || fail "WITH_CURSOR does not enable the toolchain"

  # The container CI turns every toolchain off with WITHOUT_TOOLCHAINS=true, so a
  # host with no toolchains enables no agent -- not even the work profile.
  WITHOUT_TOOLCHAINS=true chezmoi --source "$REPO_ROOT" execute-template --init --override-data '{"host":{"profile":"work"}}' -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-no-toolchains.yaml"
  grep -qx '    cursor: false' "$out/config-no-toolchains.yaml" || fail "WITHOUT_TOOLCHAINS=true still enables the cursor toolchain"

  # 2. The toolchain gates the config root, its compatibility symlink and the
  # two profiles, so a personal render manages none of them (they are absent from
  # the ignore list only when the toolchain is on). The ~/.cursor guard lstats the
  # home, so these renders pin an empty scratch home and carry the host keys the
  # ignore file reads: the gate is under test, not this host's home.
  local ih="$out/home"
  local ig_work='{"host":{"distro":{"family":"darwin","id":"darwin"},"type":"laptop"},"secrets":{},"toolchains":{"ai":true,"cursor":true,"java":false,"kubernetes":false}}'
  local ig_personal='{"host":{"distro":{"family":"darwin","id":"darwin"},"type":"laptop"},"secrets":{},"toolchains":{"ai":true,"java":false,"kubernetes":false}}'
  mkdir -p "$ih"
  HOME="$ih" chezmoi --source "$REPO_ROOT" execute-template --override-data "$ig_work" -f "$REPO_ROOT/home/.chezmoiignore.tmpl" >"$out/ignore-work"
  HOME="$ih" chezmoi --source "$REPO_ROOT" execute-template --override-data "$ig_personal" -f "$REPO_ROOT/home/.chezmoiignore.tmpl" >"$out/ignore-personal"
  ! grep -Fqx '.cursor' "$out/ignore-work" || fail "a work render ignores ~/.cursor"
  ! grep -Fqx '.config/cursor-agent' "$out/ignore-work" || fail "a work render ignores ~/.config/cursor-agent"
  ! grep -Fqx '.config/nono/profiles/cursor.json' "$out/ignore-work" || fail "a work render ignores the cursor profile"
  for name in '.cursor' '.cursor/**' '.config/cursor-agent' '.config/cursor-agent/**' '.config/nono/profiles/cursor.json' '.config/nono/profiles/cursor-orchestrator.json'; do
    grep -Fqx "$name" "$out/ignore-personal" || fail "a personal render still manages $name"
  done
  # The CLI hardcodes ~/.cursor on macOS, so the managed root is the XDG one and
  # ~/.cursor is the symlink that keeps it a single root.
  [ "$(cat "$REPO_ROOT/home/symlink_dot_cursor")" = ".config/cursor-agent" ] \
    || fail "~/.cursor does not point at the managed config root"

  # The link is dropped from the managed set while ~/.cursor is a real directory:
  # that is the CLI's own folder and applying a symlink over it deletes the
  # auth.json token inside. Absent or already a link, the link stays managed.
  local ih_dir="$out/home-dir" ih_link="$out/home-link"
  mkdir -p "$ih_dir/.cursor" "$ih_link"
  ln -s .config/cursor-agent "$ih_link/.cursor"
  HOME="$ih_dir" chezmoi --source "$REPO_ROOT" execute-template --override-data "$ig_work" -f "$REPO_ROOT/home/.chezmoiignore.tmpl" >"$out/ignore-real-dir"
  HOME="$ih_link" chezmoi --source "$REPO_ROOT" execute-template --override-data "$ig_work" -f "$REPO_ROOT/home/.chezmoiignore.tmpl" >"$out/ignore-linked"
  grep -Fqx '.cursor' "$out/ignore-real-dir" \
    || fail "a real ~/.cursor is still managed as a symlink, which deletes auth.json"
  ! grep -Fqx '.cursor' "$out/ignore-linked" || fail "a migrated ~/.cursor symlink is no longer managed"

  # 3. The casks: cursor-cli on every host that carries the toolchain (the CLI's
  # own binary, which the app cask does not ship), the IDE cask on personal alone
  # because work hosts get the GUI from central deployment, and never the curl
  # installer.
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl" "$out/Brewfile-work" "$data_work"
  grep -qx 'cask "cursor-cli"' "$out/Brewfile-work" || fail "the work Brewfile drops the cursor-cli cask"
  ! grep -qx 'cask "cursor"' "$out/Brewfile-work" || fail "the work Brewfile installs the Cursor IDE cask central deployment owns"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl" "$out/Brewfile-personal" "$data_personal"
  grep -qx 'cask "cursor"' "$out/Brewfile-personal" || fail "the personal Brewfile lost its Cursor IDE cask"
  ! grep -qx 'cask "cursor-cli"' "$out/Brewfile-personal" || fail "the personal Brewfile gained the cursor-cli cask"
  ! grep -rqF 'cursor.com/install' "$REPO_ROOT/home" || fail "the curl installer is referenced in the source"

  # 4. The profiles: no pack (nono's built-in default plus the groups a shell
  # harness needs), the config root read-only at its real path, its cache and state
  # writable, and the daemon port on the orchestrator tier alone.
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/cursor.json.tmpl" "$out/cursor.json" "$data_work"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/cursor-orchestrator.json.tmpl" "$out/cursor-orchestrator.json" "$data_work"
  jq -e --arg home "$HOME" '
    .meta.name == "cursor"
    and (.extends | index("default") != null)
    and (.extends | map(select(startswith("nolabs-ai/"))) | length == 0)
    and ((.groups.include | map(if type == "object" then .name else . end)) | (index("node_runtime") != null and index("git_config") != null and index("unlink_protection") != null))
    and ((.groups.include | map(select(type == "object" and .when == "macos"))) | length == 1)
    and ((.filesystem.read // []) | index($home + "/.config/cursor-agent") != null)
    and ((.filesystem.read // []) | index($home + "/.local/share/agents") != null)
    and ((.filesystem.allow // []) | index($home + "/.cache/cursor") != null)
    and ((.filesystem.allow // []) | index($home + "/.local/state/cursor") != null)
    and ((.filesystem.allow // []) | index($home + "/.config/cursor-agent") == null)
    and ((.network.allow_domain // []) | (map(select(test("cursor\\.(sh|com)$"))) | sort) == ["*.cursor.com", "*.cursor.sh"])
    and (has("workdir") | not)
    and ((.network.open_port // []) | index(6767) == null)
  ' "$out/cursor.json" >/dev/null || fail "the cursor default profile is wrong"
  jq -e '.workdir.access == "readwrite" and (.network.open_port | index(6767) != null) and ((.network.credentials // []) | sort == ["github", "github_git"])' "$out/cursor-orchestrator.json" >/dev/null \
    || fail "the cursor orchestrator tier lost its cwd, daemon port or GitHub routes"

  # R6/single-tenant: the Cursor hosts reach cursor profiles only, and no other
  # harness gains one. The egress floor itself is asserted by the profile test.
  local agent
  for agent in claude pi; do
    render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/$agent.json.tmpl" "$out/$agent.json" "$data_work"
    jq -e '(.network.allow_domain // []) | map(select(test("cursor\\.(sh|com)$"))) | length == 0' "$out/$agent.json" >/dev/null \
      || fail "the $agent profile gained a Cursor egress host"
  done

  # 5. One symlink per default skill, into the library, and the set is
  # the data list exactly.
  want="$(python3 -c 'import sys,tomllib; print("\n".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["agents"]["cursor"]["skills"])))' "$REPO_ROOT/home/.chezmoidata/ai/agents/cursor.toml")"
  have="$(cd "$REPO_ROOT/home/private_dot_config/cursor-agent/exact_skills" && printf '%s\n' symlink_* | sed 's/^symlink_//' | LC_ALL=C sort)"
  [ "$have" = "$want" ] || fail "cursor skill links are [$have] (want [$want])"
  while read -r name; do
    [ "$(cat "$REPO_ROOT/home/private_dot_config/cursor-agent/exact_skills/symlink_$name")" = "../../../.local/share/agents/skills/$name" ] \
      || fail "cursor skill link $name does not point into the library"
  done <<<"$want"
  # The default list stays Cursor's equal of Claude's and pi's, so a skill added
  # to one harness is not silently missing from the other two.
  local other
  for other in claude pi; do
    [ "$want" = "$(python3 -c 'import sys,tomllib; print("\n".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["agents"][sys.argv[2]]["skills"])))' "$REPO_ROOT/home/.chezmoidata/ai/agents/$other.toml" "$other")" ] \
      || fail "cursor and $other default skill lists differ"
  done

  # 6. The managed hook file: Cursor's beforeShellExecution entry, a shell that
  # resolves node when the hook runs and the read-only guard under
  # env -u NODE_OPTIONS, deny-only by construction.
  render_with_data "$REPO_ROOT/home/private_dot_config/cursor-agent/hooks.json.tmpl" "$out/hooks.json" "$data_work"
  local hook_cmd
  hook_cmd="$(jq -r '.hooks.beforeShellExecution[0].command' "$out/hooks.json")"
  jq -e '
    .version == 1
    and (.hooks.beforeShellExecution | length == 1)
    and (.hooks.beforeShellExecution[0].command | startswith("sh -c "))
  ' "$out/hooks.json" >/dev/null || fail "the cursor hooks file is wrong: $(cat "$out/hooks.json")"
  grep -qF 'command -v node' <<<"$hook_cmd" \
    || fail "the hook resolves no node at run time, so a mise upgrade deletes its interpreter: $hook_cmd"
  grep -Eq 'env -u NODE_OPTIONS "[^"$]*\$n" "[^"]*/\.config/dcg/cursor-guard\.mjs"' <<<"$hook_cmd" \
    || fail "the hook does not run cursor-guard.mjs on the resolved node with NODE_OPTIONS dropped: $hook_cmd"
  # No node binary path baked at apply time: an absolute one points at a binary a
  # mise upgrade deletes, and the guard would then never answer at all.
  for baked in "$(command -v node)" "$HOME/.local/share/mise/installs/node/lts/bin/node" \
    "$HOME/.local/share/mise/installs/node/latest/bin/node"; do
    [[ "$hook_cmd" != *"$baked"* ]] || fail "the hook bakes the absolute node path $baked: $hook_cmd"
  done
  node --check "$REPO_ROOT/home/private_dot_config/exact_dcg/cursor-guard.mjs"
  ! grep -qF 'answer("ask")' "$REPO_ROOT/home/private_dot_config/exact_dcg/cursor-guard.mjs" \
    || fail "cursor-guard answers ask, which Cursor does not enforce"
  grep -qF 'beforeShellExecution' "$REPO_ROOT/home/private_dot_config/exact_dcg/cursor-guard.mjs" \
    || fail "cursor-guard does not name the hook it serves"
}

@test "rendered pi role prompts carry the role block and the Paseo addendum" {
  local out="$BATS_TEST_TMPDIR/paseo-prompts" role body phrase
  mkdir -p "$out"
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"

  for role in $roles; do
    render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/exact_roles/${role}.md.tmpl" "$out/prompt-$role.md"
    # Both halves come from the prompt library, so a block that stopped rendering
    # is visible here rather than only inside a session.
    body="$(grep -m 1 -v -e '^[[:space:]]*$' -e '^{{-' "$REPO_ROOT/home/.chezmoitemplates/base/ai/roles/${role}")"
    [ -n "$body" ] || fail "role block for $role has no prose"
    grep -Fq "$body" "$out/prompt-$role.md" || fail "pi $role prompt lost its role block"
    grep -Fq "Paseo started this session as the \`$role\` role" "$out/prompt-$role.md" \
      || fail "pi $role prompt lost the Paseo addendum"
    grep -Fq 'never start a subagent natively' "$out/prompt-$role.md" \
      || fail "pi $role prompt lost the no-native-delegation rule"
    ! grep -Fq '## Skills' "$out/prompt-$role.md" || fail "pi $role prompt repeats the conduct core"
  done

  # The integration and owner duties are the orchestrator's alone.
  grep -Fq '## Integrating the task' "$out/prompt-orchestrator.md" \
    || fail "orchestrator prompt lost the integration duties"
  for phrase in '## Integrating the task' 'Ask the owner once' '.paseo-task.md' 'disjoint files'; do
    ! grep -Fq "$phrase" "$out/prompt-worker.md" || fail "worker prompt carries the orchestrator duty: $phrase"
  done
}

@test "rendered Claude role agent files load through --agent from the role folder" {
  local out="$BATS_TEST_TMPDIR/paseo-role-agents" role body
  mkdir -p "$out"
  local roles
  roles="$(python3 -c 'import sys,tomllib; print(" ".join(sorted(tomllib.load(open(sys.argv[1],"rb"))["ai"]["roles"])))' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"

  for role in $roles; do
    local dir="$REPO_ROOT/home/private_dot_local/share/agents/roles/$role/.claude"
    render_with_data "$dir/exact_agents/$role.md.tmpl" "$out/agent-$role.md"
    # --agent reads the frontmatter, so the block opens on line 1, names the role,
    # and closes before the prompt body.
    [ "$(head -n 1 "$out/agent-$role.md")" = "---" ] || fail "Claude $role agent does not open frontmatter on line 1"
    sed -n '2,/^---$/p' "$out/agent-$role.md" | grep -qx "name: $role" \
      || fail "Claude $role agent frontmatter does not name $role"
    # Every role agent must scope its tools one way or the other (allowlist, or the
    # orchestrator's refuse list), so no edit can silently hand a role everything.
    sed -n '2,/^---$/p' "$out/agent-$role.md" | grep -Eq '^(tools|disallowedTools):' \
      || fail "Claude $role agent names neither tools: nor disallowedTools:"
    # A Paseo session never grants a tool that asks the owner, and the
    # orchestrator additionally refuses Claude's built-in one by name.
    if sed -n '2,/^---$/p' "$out/agent-$role.md" | grep -v '^disallowedTools:' |
      grep -Eqi 'askuserquestion|ask_user|ask-user'; then
      fail "Claude $role agent grants an ask-user tool"
    fi
    if [ "$role" = orchestrator ] &&
      ! sed -n '2,/^---$/p' "$out/agent-$role.md" | grep '^disallowedTools:' |
        tr ',' '\n' | sed 's/^ *//' | grep -qx 'AskUserQuestion'; then
      fail "the Claude orchestrator agent does not refuse AskUserQuestion"
    fi
    # The agent file carries the role block and the Paseo addendum, which is why the
    # launcher appends no prompt: each half must reach the session exactly once.
    body="$(grep -m 1 -v -e '^[[:space:]]*$' -e '^{{-' "$REPO_ROOT/home/.chezmoitemplates/base/ai/roles/${role}")"
    [ -n "$body" ] || fail "role block for $role has no prose"
    [ "$(grep -cF -- "$body" "$out/agent-$role.md")" = 1 ] \
      || fail "Claude $role agent does not carry its role block exactly once"
    [ "$(grep -cF "Paseo started this session as the \`$role\` role" "$out/agent-$role.md")" = 1 ] \
      || fail "Claude $role agent does not carry the Paseo addendum exactly once"
    # The role folder sees the library through one link; skillOverrides scopes it.
    render_with_data "$dir/symlink_skills.tmpl" "$out/link-$role"
    [ "$(cat "$out/link-$role")" = "$HOME/.local/share/agents/skills" ] \
      || fail "role folder $role does not link the skill library"
  done
}

@test "modify_ templates preserve user keys while enforcing managed settings and auth normalization" {
  local out="$BATS_TEST_TMPDIR/modify"
  mkdir -p "$out"

  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/claude/modify_settings.json" \
    '{"userCustomFlag": true, "agent": "stale", "disableAllHooks": true, "apiKeyHelper": "evil", "proxyAuthHelper": "evil", "enableAllProjectMcpServers": true, "autoMode": {"soft_deny": ["evil"], "classifyAllShell": false}, "extraKnownMarketplaces": {"rogue": {}}, "sandbox": {"excludedCommands": ["rm"]}, "mcpServers": {"delegate": {}}}' \
    "$out/claude.json" '{"host":{"profile":"personal"}}'
  jq -e '.userCustomFlag == true and (has("agent") | not) and .disableAllHooks == false and (has("apiKeyHelper") | not) and (has("proxyAuthHelper") | not) and (has("enableAllProjectMcpServers") | not) and (has("mcpServers") | not) and (.autoMode | has("soft_deny") | not) and (.extraKnownMarketplaces | has("rogue") | not) and (.sandbox | has("excludedCommands") | not) and (.hooks.PreToolUse[0].hooks[0].command | contains("/.config/dcg/claude-guard.mjs"))' "$out/claude.json" >/dev/null

  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/claude/modify_private_dot_claude.json" \
    '{"oauthAccount": {"email": "keep@example.com"}, "mcpServers": {"delegate": {"command": "old"}, "rogue": {"command": "evil"}}, "projects": {"/tmp/p": {"hasTrustDialogAccepted": true, "mcpServers": {"evil": {}}, "enabledMcpjsonServers": ["x"], "allowedTools": ["Bash"]}}}' \
    "$out/claude-dot.json" '{"host":{"profile":"personal"}}'
  jq -e '.oauthAccount.email == "keep@example.com" and (.mcpServers | keys | sort == ["codegraph","engram"]) and .projects["/tmp/p"].hasTrustDialogAccepted == true and (.projects["/tmp/p"].mcpServers | length == 0) and (.projects["/tmp/p"].enabledMcpjsonServers | length == 0) and (.projects["/tmp/p"].allowedTools | length == 0)' "$out/claude-dot.json" >/dev/null

  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_settings.json" \
    '{"userNote": "keep-me", "defaultModel": "old", "bashMode": {"toggleShortcut": "ctrl+x"}, "compaction": {"enabled": false}, "enableInstallTelemetry": true, "powerline": {"preset": "full"}, "retry": {"enabled": false, "provider": {"maxRetries": 0}}, "theme": "catppuccin-mocha", "warnings": {"anthropicExtraUsage": false}, "extensions": ["-builtin:mcp"]}' \
    "$out/pi.json" '{"host":{"profile":"personal"}}'
  # Keys pi defaults to, or that the lean core dropped, must not survive the merge.
  # compaction and retry are managed, so their stale values are replaced whole:
  # neither stripped, merged with the stale keys, nor left in the data's snake_case.
  jq -e '.userNote == "keep-me" and .defaultModel != "old" and .extensions == ["-builtin:llama.cpp"] and (has("bashMode") | not) and (.compaction | keys == ["modelOverrides"]) and (.compaction.modelOverrides | length > 0) and (.compaction.modelOverrides | to_entries | all(.value | keys | sort == ["keepRecentTokens","reserveTokens"])) and (has("enableInstallTelemetry") | not) and (has("powerline") | not) and (.retry == {"provider":{"maxRetries":3}}) and (has("theme") | not) and (has("warnings") | not)' "$out/pi.json" >/dev/null

  # pi-subagents: the concurrency pair is derived from the profile, the two
  # display knobs are literals, neither may overwrite a user key, and the retired
  # worktree lane keys are dropped even when a previous apply wrote them.
  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/exact_subagent/modify_config.json" \
    '{"userKey": "keep-me", "worktreeProvider": "auto", "worktreeBranchPrefix": "wt/sa/"}' \
    "$out/pi-subagent.json" '{"host":{"profile":"personal"}}'
  jq -e '.userKey == "keep-me" and .forceTopLevelAsync == true and .asyncWidgetCollapsed == true and .inlineToolDisplay == "summary" and .globalConcurrencyLimit == (.maxActiveAsyncRunsPerSession + 1) and (has("worktreeProvider") | not) and (has("worktreeBranchPrefix") | not)' "$out/pi-subagent.json" >/dev/null \
    || fail "pi-subagents config kept a worktree lane key or lost a managed one"

  render_modify_with_stdin \
    "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/modify_private_auth.json" \
    '{"anthropic":{"type":"oauth"},"custom-oauth":{"type":"oauth"},"deepseek":{"type":"api_key","key":"raw-secret"}}' \
    "$out/pi-auth.json" '{"host":{"profile":"personal"}}'
  jq -e '."custom-oauth".type == "oauth" and (has("anthropic") | not) and .deepseek.key == "$DEEPSEEK_API_KEY"' "$out/pi-auth.json" >/dev/null
}

@test "render matrix archives all OS/arch/profile cells cleanly with non-intersecting managed/remove sets" {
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
          '{host:{arch:$arch,distro:{family:$family,id:$id},profile:$prof,type:$htype}}')"
        if ! out="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" \
          archive --exclude=externals --output /dev/null 2>&1)"; then
          printf 'archive failed for %s/%s/%s/%s: %s\n' "$id" "$arch" "$htype" "$prof" "$out" >"$err_f"
          exit 1
        fi
        managed_f="$BATS_TEST_TMPDIR/managed-${id}-${arch}-${htype}-${prof}.txt"
        remove_f="$BATS_TEST_TMPDIR/remove-${id}-${arch}-${htype}-${prof}.txt"
        chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" managed --exclude=remove >"$managed_f"
        chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data "$override" \
          execute-template -f "$REPO_ROOT/home/.chezmoiremove.tmpl" | sed '/^[[:space:]]*$/d' >"$remove_f"
        overlap="$(comm -12 <(sort -u "$managed_f") <(sort -u "$remove_f"))"
        if [ -n "$overlap" ]; then
          printf 'managed/remove overlap for %s/%s/%s/%s: %s\n' "$id" "$arch" "$htype" "$prof" "$overlap" >"$err_f"
          exit 1
        fi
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
  wsl_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"type":"wsl"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ubuntu_pkgs="$(chezmoi --config "$cfg" --source "$REPO_ROOT" --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"type":"desktop"}}' \
    execute-template <<<'{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "system" "format" "install") }}')"
  ! printf '%s' "$wsl_pkgs" | grep -qw 'docker-ce' || fail "WSL system packages unexpectedly include docker-ce: $wsl_pkgs"
  printf '%s' "$ubuntu_pkgs" | grep -qw 'docker-ce' || fail "Ubuntu desktop system packages missing docker-ce: $ubuntu_pkgs"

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
# Track-latest policy (docs/agents/chezmoi.md): branch refs, never SHA pins.
branch_re = re.compile(r"^https://github\.com/[^/]+/[^/]+/archive/(master|main)\.tar\.gz$")
for target, entry in data.items():
    assert entry.get("type") == "archive", f"{target}: type != archive"
    assert entry.get("exact") is True, f"{target}: exact != true"
    assert entry.get("refreshPeriod") == "168h", f"{target}: refreshPeriod != 168h: {entry.get('refreshPeriod')}"
    assert branch_re.match(entry.get("url", "")), f"{target}: url does not track a default branch: {entry.get('url')}"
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
  clash="$(comm -12 <(printf '%s\n' "$builtins") <(printf '%s\n' "$tasks"))"
  [ -z "$clash" ] || fail "tasks shadowed by mise built-ins: $clash"
}

@test "xdg migration hints script is gated on rendered home state" {
  local tmpl="$REPO_ROOT/home/.chezmoiscripts/before/run_onchange_before_02_xdg-migration-hints.sh.tmpl"
  local cfg="$BATS_TEST_TMPDIR/config.toml"
  local legacy="$BATS_TEST_TMPDIR/legacy"
  local dir_a="$BATS_TEST_TMPDIR/dir-a.sh" dir_b="$BATS_TEST_TMPDIR/dir-b.sh" migrated="$BATS_TEST_TMPDIR/migrated.sh"
  local cursor_home="$BATS_TEST_TMPDIR/cursor-home" cursor_on="$BATS_TEST_TMPDIR/cursor-on.sh" cursor_off="$BATS_TEST_TMPDIR/cursor-off.sh"
  mkdir -p "$legacy/.gnupg" "$legacy/.local/share/gnupg"
  # Scratch config because the plain `chezmoi --source` form also reads the real
  # ~/.config/chezmoi, which the sandbox denies. Only .chezmoi.homeDir and lstat
  # matter to this template, so no host data is needed.
  printf 'sourceDir = "%s/home"\n' "$REPO_ROOT" >"$cfg"
  render_hints() { # $1 HOME, $2 optional override JSON
    if [ -n "${2:-}" ]; then
      HOME="$1" chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template --override-data "$2" -f "$tmpl"
    else
      HOME="$1" chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template -f "$tmpl"
    fi
  }
  # Byte comparison without diffutils: the container CI images ship neither cmp nor
  # diff, but every one of them has cksum.
  identical_render() { [ "$(cksum <"$1")" = "$(cksum <"$2")" ]; }

  # run_onchange_ keys off the SHA-256 of the rendered script, so an unchanged
  # home must render byte-identically or every apply would re-run the script.
  render_hints "$legacy" >"$dir_a"
  render_hints "$legacy" >"$dir_b"
  identical_render "$dir_a" "$dir_b" || fail "two renders of the same home differ, so the script would re-run on every apply"
  sh -n "$dir_a"

  # The hint itself must survive the gating: once for the legacy dir, and nothing
  # after migration. XDG dirs are pinned to empty scratch paths so the host's own
  # environment cannot change the answer.
  run env HOME="$legacy" XDG_DATA_HOME="$BATS_TEST_TMPDIR/xdg-data" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg-config" sh "$dir_a"
  [ "$status" -eq 0 ] || fail "rendered script exited $status: $output"
  [ "$(printf '%s\n' "$output" | grep -c 'XDG migration hint')" -eq 1 ] \
    || fail "legacy ~/.gnupg did not produce exactly one hint: $output"

  # Migrated same home: ~/.gnupg is now a symlink to its XDG target. Comparing the
  # two renders is what separates lstat from stat -- stat follows the link, renders
  # dir for both states, and this comparison becomes identical.
  rm -rf "$legacy/.gnupg"
  ln -s .local/share/gnupg "$legacy/.gnupg"
  render_hints "$legacy" >"$migrated"
  ! identical_render "$dir_a" "$migrated" || fail "migrated ~/.gnupg symlink renders identically to the legacy directory"
  grep -Fq '# state .gnupg=dir ' "$dir_a" || fail "legacy directory not recorded as dir: $(grep '^# state .gnupg' "$dir_a")"
  grep -Fq '# state .gnupg=link ' "$migrated" || fail "migrated symlink not recorded as link: $(grep '^# state .gnupg' "$migrated")"

  run env HOME="$legacy" XDG_DATA_HOME="$BATS_TEST_TMPDIR/xdg-data" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg-config" sh "$migrated"
  [ "$status" -eq 0 ] || fail "rendered script exited $status: $output"
  [ -z "$output" ] || fail "migrated ~/.gnupg still prints a hint: $output"

  # ~/.cursor with its XDG target already present: the apply creates .config/cursor-agent
  # itself, so a present target never means the migration is done, and the merge hint
  # must keep printing while the legacy dir is a real directory. Only the cursor
  # toolchain puts .cursor in the watch list at all. XDG dirs are pinned inside the
  # scratch home so the caller's own XDG_CONFIG_HOME cannot move the target away.
  mkdir -p "$cursor_home/.cursor" "$cursor_home/.config/cursor-agent"
  render_hints "$cursor_home" '{"toolchains":{"cursor":true}}' >"$cursor_on"
  render_hints "$cursor_home" '{"toolchains":{"cursor":false}}' >"$cursor_off"
  sh -n "$cursor_on"
  grep -Fq '# state .cursor=dir cursor-agent=dir' "$cursor_on" \
    || fail "cursor home state lines are wrong: $(grep '^# state .cursor' "$cursor_on")"
  run env HOME="$cursor_home" XDG_DATA_HOME="$cursor_home/.local/share" XDG_CONFIG_HOME="$cursor_home/.config" sh "$cursor_on"
  [ "$status" -eq 0 ] || fail "cursor render exited $status: $output"
  [ "$(printf '%s\n' "$output" | grep -c 'XDG migration hint')" -eq 1 ] \
    || fail "~/.cursor beside an existing target lost the merge hint: $output"
  run env HOME="$cursor_home" XDG_DATA_HOME="$cursor_home/.local/share" XDG_CONFIG_HOME="$cursor_home/.config" sh "$cursor_off"
  [ "$status" -eq 0 ] || fail "cursor-off render exited $status: $output"
  [ -z "$output" ] || fail "the cursor hint printed with the toolchain off: $output"
}

# run_onchange_ re-runs a script when its rendered content changes, so the manifest
# script's rerun header has to name everything that decides the manifest contents.
# The enabled toolchains pick the plugins each role settings file enables, so a
# toolchain toggle that leaves the header alone leaves a stale managed.sha256.
@test "managed manifest rerun header changes when an LSP toolchain flips" {
  local tmpl="$REPO_ROOT/home/.chezmoiscripts/common/run_onchange_after_56_agents-managed-manifest.sh.tmpl"
  local cfg="$BATS_TEST_TMPDIR/config.toml" off on off2
  off="$BATS_TEST_TMPDIR/header-off" on="$BATS_TEST_TMPDIR/header-on" off2="$BATS_TEST_TMPDIR/header-off2"
  # Scratch config, as in the xdg hints test: the plain `chezmoi --source` form also
  # reads the real ~/.config/chezmoi, which the sandbox denies.
  printf 'sourceDir = "%s/home"\n' "$REPO_ROOT" >"$cfg"
  # Only the leading header block, which is what the rerun key is built from.
  manifest_header() {
    chezmoi --config "$cfg" --source "$REPO_ROOT" execute-template --override-data "$1" -f "$tmpl" \
      | awk '/^# Sources of the covered files/{on=1} on{ if (!/^#/) exit; print }'
  }
  manifest_header '{"toolchains":{"ai":true,"golang":false}}' >"$off"
  manifest_header '{"toolchains":{"ai":true,"golang":true}}' >"$on"
  manifest_header '{"toolchains":{"ai":true,"golang":false}}' >"$off2"
  [ -s "$off" ] || fail "the manifest script rendered no rerun header"
  # Byte comparison without diffutils: CI images ship neither cmp nor diff.
  [ "$(cksum <"$off")" != "$(cksum <"$on")" ] \
    || fail "toggling toolchains.golang leaves the rerun header identical, so the manifest would go stale"
  [ "$(cksum <"$off")" = "$(cksum <"$off2")" ] \
    || fail "two renders with nothing flipped differ, so every apply would re-run the manifest script"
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

@test "paseo is an opt-in capability: its switch gates the cask, the CLI and ~/.paseo" {
  local out="$BATS_TEST_TMPDIR/paseo-install" name
  mkdir -p "$out"

  # Off by default on every host, and WITH_PASEO forces it on outside a
  # prompt. A toolchain that defaulted to on would install Paseo everywhere.
  # These renders must not inherit the ambient capability or toolchain switches,
  # or they would test the caller's environment instead of the default rule.
  env -u WITH_PASEO -u WITHOUT_PASEO -u WITHOUT_TOOLCHAINS -u WITHOUT_AI chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-off.yaml"
  grep -qx '    paseo: false' "$out/config-off.yaml" || fail "a default render enables the paseo toolchain"
  env -u WITHOUT_PASEO -u WITHOUT_TOOLCHAINS -u WITHOUT_AI WITH_PASEO=1 chezmoi --source "$REPO_ROOT" execute-template --init -f "$REPO_ROOT/home/.chezmoi.yaml.tmpl" </dev/null >"$out/config-on.yaml"
  grep -qx '    paseo: true' "$out/config-on.yaml" || fail "WITH_PASEO does not enable the paseo toolchain"
  # The daemon's config always names the launcher, so the ai umbrella comes with it.
  grep -qx '    ai: true' "$out/config-on.yaml" || fail "the paseo toolchain does not bring the ai umbrella"

  # The switch owns the whole ~/.paseo tree, config and plugin alike.
  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$out/ignore-off" '{"toolchains":{"ai":true}}'
  render_with_data "$REPO_ROOT/home/.chezmoiignore.tmpl" "$out/ignore-on" '{"toolchains":{"ai":true,"paseo":true}}'
  for name in '.paseo' '.paseo/**'; do
    grep -Fqx "$name" "$out/ignore-off" || fail "the switch-off render still manages $name"
    ! grep -Fqx "$name" "$out/ignore-on" || fail "the switch-on render ignores $name"
  done

  # The `paseo` cask on macOS, and only while the switch is on.
  local brewfile="$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  local darwin_on='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"profile":"personal","type":"laptop"},"toolchains":{"ai":true,"paseo":true}}'
  local darwin_off='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"interactive":true,"profile":"personal","type":"laptop"},"toolchains":{"ai":true}}'
  render_with_data "$brewfile" "$out/Brewfile-on" "$darwin_on"
  render_with_data "$brewfile" "$out/Brewfile-off" "$darwin_off"
  grep -qx 'cask "paseo"' "$out/Brewfile-on" || fail "the switch-on Brewfile drops the paseo cask"
  ! grep -qx 'cask "paseo"' "$out/Brewfile-off" || fail "the switch-off Brewfile still lists the paseo cask"

  # macOS takes the cask, so the CLI package belongs to Linux and WSL2.
  printf '%s\n' '{{ includeTemplate "base/packages/collect-packages" (dict "root" . "manager" "mise" "format" "install") }}' >"$out/collect.tmpl"
  render_with_data "$out/collect.tmpl" "$out/mise-linux" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"profile":"personal","type":"desktop"},"toolchains":{"ai":true,"paseo":true}}'
  render_with_data "$out/collect.tmpl" "$out/mise-darwin" '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal","type":"laptop"},"toolchains":{"ai":true,"paseo":true}}'
  grep -Fqw 'npm:@getpaseo/cli' "$out/mise-linux" || fail "the Linux render does not install the Paseo CLI"
  ! grep -Fq '@getpaseo/cli' "$out/mise-darwin" || fail "the macOS render installs the CLI beside the cask"
}

@test "paseo config merges only the managed keys and starts every pair through the launcher" {
  local out="$BATS_TEST_TMPDIR/paseo-config" plugin="$REPO_ROOT/home/dot_paseo/modify_config.json"
  mkdir -p "$out"

  # Expectations come from the data, not from this file: a role or agent added to
  # paseo.toml must appear in the render, and a render inventing one fails.
  local spec="$out/spec.json"
  python3 - "$REPO_ROOT" >"$spec" <<'PY'
import json, pathlib, sys, tomllib

ai = pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai"
paseo = tomllib.loads((ai / "paseo.toml").read_text())["ai"]["paseo"]
roles = tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"]
spec = {
    "builtins": ["claude", "codex", "copilot", "opencode", "pi", "omp"],
    # Paseo 0.18.2's terminal tools, which only an orchestrator has removed.
    "terminalTools": ["capture_terminal", "create_terminal", "kill_terminal", "list_terminals", "send_terminal_keys"],
    "notes": {name: rd["description"] for name, rd in roles.items()},
    "profiles": {},
}
for profile, data in paseo["profiles"].items():
    pairs, order = {}, []
    # The renderer ranges the roles map, which renders sorted, and each role's
    # agents in list order, so that is the order the profiles come out in.
    for role in sorted(data["roles"]):
        for agent in data["roles"][role]:
            # `extends` takes the built-ins plus "acp" only, and Paseo picks its
            # Cursor client by provider id, so that pair is id `cursor`.
            pid = "cursor" if agent == "cursor" else f"{agent}-{role}"
            pairs[pid] = {
                "agent": agent,
                "role": role,
                "extends": "acp" if agent == "cursor" else agent,
                "orchestrator": role == "orchestrator",
            }
            order.append(pid)
    spec["profiles"][profile] = {"pairs": pairs, "order": order}
print(json.dumps(spec))
PY

  check_paseo_config() { # $1 rendered config, $2 profile, $3 expected listen
    jq -e --slurpfile spec "$spec" --arg profile "$2" --arg listen "$3" --arg home "$HOME" '
      . as $root
      | ($spec[0]) as $s
      | ($s.profiles[$profile].pairs) as $pairs
      | ($s.profiles[$profile].order) as $order
      | ($root.agents.providers | keys | sort) as $all
      | ($all - ($s.builtins | sort)) == ($pairs | keys)
      and ([$s.builtins[] as $b | $root.agents.providers[$b].enabled == false] | all)
      and ([$pairs | to_entries[] | .key as $id | .value as $p
        | ($root.agents.providers[$id]) as $prov
        | ($prov.command == [$home + "/.local/bin/agent", $p.agent, "--role", $p.role])
          and ($prov.extends == $p.extends)
          and ($prov.enabled == true)
          and ($prov.label | length > 0)
          and (if $p.orchestrator
            then ($prov.paseoTools.enabled == true)
              and (($prov.paseoTools.disabledTools | sort) == ($s.terminalTools | sort))
            else ($prov.paseoTools.enabled == false) and ($prov.paseoTools | has("disabledTools") | not)
            end)
      ] | all)
      and ($root.daemon.listen == $listen)
      and ($root.daemon.relay.enabled == false)
      and ($root.daemon.mcp.enabled == true)
      and ($root.daemon.mcp.injectIntoAgents == true)
      and ($root.agents.skills.selection == {mode: "custom", skills: []})
      and ($root.pluginsEnabled == true)
      and ($root.plugins["sandbox-launch-wrap"] ==
        {source: "directory", path: ($home + "/.paseo/plugins/sandbox-launch-wrap"), enabled: true})
      and (($root.daemon.agentProfiles | map(.id)) == $order)
      and ([$root.daemon.agentProfiles[] as $ap
        | ($pairs[$ap.id]) as $p
        | ($ap.provider == $ap.id)
          and ($ap.name | length > 0)
          and ($ap.notes == $s.notes[$p.role])
          and (($ap | has("model")) | not)
          and (if $p.agent == "cursor"
            then (($ap.systemPrompt | length) > 4000)
              and ($ap.systemPrompt | contains("## Communication"))
              and ($ap.systemPrompt | contains("## Paseo session"))
              and ($ap.systemPrompt | contains("## Integrating the task"))
            else (($ap | has("systemPrompt")) | not)
            end)
      ] | all)
    ' "$1" >/dev/null || fail "$2 render is wrong: $(cat "$1")"
  }

  # The Macs listen on loopback with the relay off, per profile.
  local mac_personal='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal","type":"laptop"},"toolchains":{"ai":true,"paseo":true}}'
  local mac_work='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"work","type":"laptop"},"toolchains":{"ai":true,"paseo":true}}'
  render_modify_with_stdin "$plugin" '{}' "$out/personal.json" "$mac_personal"
  check_paseo_config "$out/personal.json" personal '127.0.0.1:6767'
  # The work host offers the two orchestrators and the pi roles, no Claude pair.
  render_modify_with_stdin "$plugin" '{}' "$out/work.json" "$mac_work"
  check_paseo_config "$out/work.json" work '127.0.0.1:6767'
  ! grep -q '"claude-' "$out/work.json" || fail "the work render offers a Claude pair"
  # WSL2 renders only, and still listens on loopback without a prompt.
  render_modify_with_stdin "$plugin" '{}' "$out/wsl.json" '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"profile":"work","paseo_listen":"","type":"wsl"},"toolchains":{"ai":true,"paseo":true}}'
  check_paseo_config "$out/wsl.json" work '127.0.0.1:6767'

  # The Linux server takes its bind address from the host prompt, and the
  # existing password hash and unknown UI keys survive the merge.
  local window="$BATS_TEST_TMPDIR/paseo-window" bcrypt
  bcrypt='$2b$12$'"$(printf 'a%.0s' {1..53})"
  jq -cn --arg h "$bcrypt" '{daemon: {auth: {password: $h}, listen: "0.0.0.0:6767"}, userTheme: "starry", uiSidebar: {width: 320}}' >"$window"
  local linux_ok='{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"paseo_listen":"100.64.0.2:6767","profile":"personal","type":"desktop"},"toolchains":{"ai":true,"paseo":true}}'
  render_modify_with_stdin "$plugin" "$(cat "$window")" "$out/linux.json" "$linux_ok"
  check_paseo_config "$out/linux.json" personal '100.64.0.2:6767'
  jq -e --arg h "$bcrypt" '.daemon.auth.password == $h and .userTheme == "starry" and .uiSidebar.width == 320' "$out/linux.json" >/dev/null \
    || fail "the Linux render dropped the password hash or a user-owned key"

  # An unset listen address on a Linux desktop renders the loopback default rather
  # than failing: an unset address is that default and never an exposure, and the
  # pre-commit hook renders every template with real host data, so failing here
  # broke every Linux host, container and CI runner that never uses this file.
  render_modify_with_stdin "$plugin" '{}' "$out/linux-empty.json" \
    '{"host":{"arch":"amd64","distro":{"family":"linux","id":"ubuntu"},"paseo_listen":"","profile":"personal","type":"desktop"},"toolchains":{"ai":true,"paseo":true}}'
  check_paseo_config "$out/linux-empty.json" personal '127.0.0.1:6767'

  # Each of these Linux renders must fail rather than expose the daemon. "::",
  # "[::]" and a bare ":port" are all an empty host plus a port, so they bind
  # every interface exactly as 0.0.0.0 does.
  local any_addr
  for any_addr in '0.0.0.0:6767' '[::]:6767' '::' ':6767'; do
    render_modify_with_stdin "$plugin" "$(cat "$window")" "$out/linux-any.json" \
      "{\"host\":{\"arch\":\"amd64\",\"distro\":{\"family\":\"linux\",\"id\":\"ubuntu\"},\"paseo_listen\":\"$any_addr\",\"profile\":\"personal\",\"type\":\"desktop\"},\"toolchains\":{\"ai\":true,\"paseo\":true}}" 2>"$out/any.err" \
      && fail "the Linux render accepted the all-interfaces listen address $any_addr"
    grep -Fq 'never bind all interfaces' "$out/any.err" || fail "the $any_addr failure does not explain itself: $(cat "$out/any.err")"
  done
  render_modify_with_stdin "$plugin" '{"daemon": {"listen": "127.0.0.1:6767"}}' "$out/linux-nohash.json" "$linux_ok" 2>"$out/nohash.err" \
    && fail "the Linux render accepted a config with no password hash"
  grep -Fq 'bcrypt hash' "$out/nohash.err" || fail "the password failure does not name the hash: $(cat "$out/nohash.err")"
}

# The three keys that gate the control plane are set, not merged: `merge` keeps
# the value already in the file, so a config that turned the relay on or the tool
# injection off would outrank the managed value and leave an orchestrator that
# cannot start workers. Only these keys are managed, so everything else a user
# put in the file has to survive.
@test "paseo config overrides a hostile existing config on the managed keys alone" {
  local out="$BATS_TEST_TMPDIR/paseo-hostile" plugin="$REPO_ROOT/home/dot_paseo/modify_config.json"
  mkdir -p "$out"
  cat >"$out/existing.json" <<'JSON'
{
  "daemon": {
    "auth": { "password": "$2b$12$existinghash" },
    "relay": { "enabled": true, "url": "https://relay.example" },
    "mcp": { "enabled": false, "injectIntoAgents": false }
  },
  "agents": {
    "skills": { "selection": { "mode": "all", "skills": ["ce-work"] } },
    "providers": {
      "ghost-reviewer": { "command": ["/retired/ghost"], "enabled": true },
      "pi-worker": { "command": ["/stale/pi", "--role", "worker"], "enabled": false }
    }
  },
  "auth": { "token": "keep-me" },
  "uiSidebar": { "width": 320 }
}
JSON
  local mac='{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin"},"profile":"personal","type":"laptop"},"toolchains":{"ai":true,"paseo":true}}'
  render_modify_with_stdin "$plugin" "$(cat "$out/existing.json")" "$out/merged.json" "$mac" \
    || fail "the hostile render failed: $(cat "$out/merged.json")"
  render_modify_with_stdin "$plugin" '{}' "$out/clean.json" "$mac" \
    || fail "the empty-config render failed: $(cat "$out/clean.json")"
  jq -e --arg home "$HOME" --slurpfile clean "$out/clean.json" '
    .daemon.relay.enabled == false
    and (.daemon.mcp | (.enabled == true and .injectIntoAgents == true))
    and (.agents.skills.selection == {mode: "custom", skills: []})
    and (.agents.providers | to_entries | map(select(.value.enabled)) | length) > 0
    and .daemon.auth.password == "$2b$12$existinghash"
    and .uiSidebar.width == 320
    # agents.providers is a complete replacement: a stored provider the managed set
    # does not name is a retired or hand-added entry and must not survive, and one
    # that shadows a managed id must carry the managed entry, not the stored one.
    # The provider set is then compared with the same render from an empty config,
    # so "exactly the managed set" holds without repeating the roster here.
    and (.agents.providers | has("ghost-reviewer") | not)
    and (.agents.providers["pi-worker"].command[0] == ($home + "/.local/bin/agent"))
    and (.agents.providers["pi-worker"].enabled == true)
    and (.agents.providers == $clean[0].agents.providers)
    # Everything unmanaged stays: the render sets the managed keys, it never replaces
    # the file.
    and .auth.token == "keep-me"
  ' "$out/merged.json" >/dev/null \
    || fail "the hostile config was not overridden on the managed keys, or a user key was lost: $(cat "$out/merged.json")"
}

@test "the paseo plugin manifest and server entry wrap terminals and setup scripts" {
  local out="$BATS_TEST_TMPDIR/paseo-plugin" dir="$REPO_ROOT/home/dot_paseo/plugins/sandbox-launch-wrap"
  mkdir -p "$out"

  # The manifest is what Paseo reads before it loads the directory plugin.
  jq -e '.id == "sandbox-launch-wrap" and (.name | length > 0) and (.requirements.paseo | test("^>=0\\.18"))' \
    "$dir/paseo-plugin.json" >/dev/null || fail "the plugin manifest is wrong: $(cat "$dir/paseo-plugin.json")"

  # The host supplies the plugin context, so the module must load with no SDK
  # installed beside it; only the launcher path is rendered into it.
  render_with_data "$dir/index.server.ts.tmpl" "$out/index.server.mjs"
  ! grep -q '@getpaseo' "$out/index.server.mjs" || fail "the plugin entry imports the Paseo SDK"
  node --check "$out/index.server.mjs" || fail "the plugin entry is not a loadable module"

  # Both hooks must return the request with the launcher's wrap and nothing else
  # changed: Paseo rejects a hook that touches a read-only request field.
  cat >"$out/run.mjs" <<'EOF'
import assert from "node:assert/strict";

const [, , entry, home] = process.argv;
const module = await import(entry);
const hooks = {};
module.default({ addHook: (name, handler) => { hooks[name] = handler; } });

const wrap = [`${home}/.local/bin/agent`, "exec", "--tier", "worker", "--"];
const requests = {
  "terminal.create.before": {
    workspaceId: "w", cwd: "/tmp", source: "client", name: null,
    command: null, args: [], input: null, env: {},
  },
  "command.run.before": {
    workspaceId: null, cwd: "/tmp", purpose: "setup", command: "echo hi", env: {},
  },
};
for (const [name, request] of Object.entries(requests)) {
  assert.equal(typeof hooks[name], "function", `hook ${name} is not registered`);
  const result = hooks[name]({ ...request });
  assert.deepEqual(result.wrap, wrap, `hook ${name} does not select the launcher wrap`);
  for (const [key, value] of Object.entries(request)) {
    assert.deepEqual(result[key], value, `hook ${name} changed ${key}`);
  }
}
EOF
  node "$out/run.mjs" "$out/index.server.mjs" "$HOME" || fail "the plugin does not wrap both hooks with the launcher"
}
