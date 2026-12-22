# AI agents, sandbox and launcher

Read this before editing `home/.chezmoidata/ai/**`, `home/.chezmoitemplates/base/ai/**`, any agent config root (`claude`, `pi`, `gemini`), a control app config (`home/private_dot_local/share/paseo/`, `home/private_dot_local/share/bb/`), the `ship` skill template, nono or DCG files, AI `run_onchange` scripts, or `home/private_dot_local/exact_bin/executable_{agent,agent-ssh,llm}`.

| To change | Edit |
| --- | --- |
| The shared roster (`orchestrator`, `explorer`, `researcher`, `worker`, `checker`, `reviewer`) | `home/.chezmoidata/ai/roles.toml` plus `home/.chezmoitemplates/ai/roles/<role>.md`; renders `exact_pi/exact_agent/exact_agents/`, `claude/exact_agents/`, and the harness-neutral `exact_agents/exact_roles/` (`~/.config/agents/roles/<role>.md`, the role briefs `ship-app` reads) |
| A role's tools, skills or where it runs | the tool list is literal in each harness agent file (`claude/exact_agents/`, `exact_pi/exact_agent/exact_agents/`), which render the shared role body under per-harness frontmatter partials (`ai/claude/agent-file`, `ai/pi/agent-file`); agy has no managed agent files; `roles.toml` holds its description, skills, MCPs, permission and its `runs_on` |
| A role's model on a harness | `home/.chezmoidata/ai/agents/<harness>.toml`, which maps every role: claude, agy and codex `{ model, effort }`, pi `<account>/<model-id>` plus effort |
| pi's alternative mappings | `home/.chezmoidata/ai/agents/pi.toml`'s `[ai.agents.pi.presets.<name>]` and the `preset_order` that derives this host's baseline; see [Routing](#routing) for the three layers |
| The MCP server catalog | `home/.chezmoidata/ai/mcp.toml`; Engram is wired into all four harnesses — claude and pi through their managed settings, agy through `gemini/config/modify_mcp_config.json`, codex through `codex/modify_private_config.toml` |
| The sandbox overlay (relocated paths, credential routes, env deny globs) | `home/.chezmoidata/ai/sandbox.toml` — plain TOML, no template directives |
| The egress allowlist | `home/.chezmoidata/ai/sandbox.toml`; its header holds the rules |
| A nono profile | `home/private_dot_config/nono/exact_profiles/<agent>.json.tmpl` over `base/ai/sandbox/render-profile`, rendering only the harness delta; each profile extends `[<pack>, "mise-dev", "agent-base", "agent-network"]`, where the shared floors are `agent-base.json` (filesystem grants, denies and the shared environment) and `agent-network.json` (the egress allowlist and `open_port` derived from `home/.chezmoidata/ai/apps.toml` plus the local-llm and engram ports). The pack is the official signed `nolabs-ai/<agent>` pack — including `nolabs-ai/codex` and `nolabs-ai/antigravity` — that `run_onchange_after_84_pull-nono-packs` refreshes; the pack list and any version pin live in `home/.chezmoidata/ai/sandbox.toml`, which that script and `mise run update` both read |
| A DCG rule, pack, or guard hook | `home/private_dot_config/exact_dcg/` (`guard-core.mjs`, `lib-node.sh`, `claude-guard.mjs`, `claude-hook.sh`, `pi-guard.ts`, `agy-guard.mjs`, `agy-hook.sh`, `codex-guard.mjs`, `codex-hook.sh`, `exact_packs/`, `config.toml`, `claude-settings.json.tmpl`, `claude-settings-nono.json.tmpl`) |
| The launcher | `home/private_dot_local/exact_bin/executable_agent`; a new agent also touches `.chezmoi.yaml.tmpl`, `base/helpers/any-agent-toolchain`, `home/.chezmoiignore.tmpl`, `base/packages/<agent>.toml`, a `sandbox.toml` agent entry, and `exact_zsh/exact_completions/_agent` |
| A harness's own settings or config | `home/.chezmoitemplates/ai/claude/settings.json` and the shared `ai/pi/settings.json`, merged by the matching `modify_` script; the account-dependent keys and auth entries are derived from the host's `ai_accounts` and that account's catalog entry in `home/.chezmoidata/ai/models.toml` |
| Shared skills and their upstream sources | `home/.chezmoidata/ai/libraries.toml`, turned into `.config/agents/skills/<name>` externals by `home/.chezmoiexternals/ai.toml.tmpl` |
| Paseo's config (providers, tool policy) | `home/private_dot_local/share/paseo/modify_config.json`, rendering `~/.local/share/paseo/config.json` with managed keys only |
| bb's config (shared skills, launch commands) | `home/private_dot_local/share/bb/modify_config.json`, rendering `~/.local/share/bb/config.json` with managed keys only, plus `home/private_dot_local/share/bb/modify_private_env.json`, rendering `~/.local/share/bb/env.json` with the managed environment: the loopback bind, the app ports from `apps.toml`, and the claude, pi and codex bridge variables |
| The `ship` skill | `home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl`, a chezmoi template that renders each role's harness — the first of its `runs_on` installed here — and that harness's model and effort; the deterministic machinery lives beside it in `ship/exact_scripts/` (`ship-preflight`, `ship-verdict`, `ship-gate`, the `ship-app` dispatcher and its `apps/` bb and Paseo adapters) |
| The local model catalog | `home/.chezmoidata/ai/models.toml` (`[ai.local]`, one entry per model with both artifacts); `host.llm_engine` picks the engine, the first model is served, and `llm` renders `local-llm/config.json` and `llama.cpp/models.ini` |

- `agent <pi|claude|cc|agy|codex>` runs `nono run --profile <harness>`; `--no-sandbox` skips nono for debugging while DCG stays on. Worktrees are `wt`'s business: the launcher has no worktree flag — create the worktree with `wt`, then launch the agent from it; the launcher only grants the lane root (`<repo>.wt/`) so a sandboxed session can write a lane it opens.
- Claude's built-in sandbox cannot start inside nono, and claude keeps only the last `--settings` source (repeated flags do not merge), so the launcher passes exactly one: `claude-settings-nono.json` when the launch will run under nono — the same guardrail partial with `sandbox.enabled=false`, `failIfUnavailable=false` and, on darwin, an autoMode "Host containment" note naming nono as the boundary — and `claude-settings.json` otherwise. A plain `claude` outside the launcher keeps the rendered sandbox block with `failIfUnavailable`. bb's `BB_CLAUDE_CODE_EXECUTABLE` points at `~/.local/bin/agent-claude`, which execs `agent claude`, so every bb-launched Claude takes the nono path.
- agy is a managed harness on hosts that list the `agy` toolchain (the personal Mac and the full profile), always Google's unmodified binary. It reads hooks only from `~/.config/gemini/config/hooks.json`, so its DCG guard is a merge-managed hooks file running `~/.config/dcg/agy-guard.mjs` behind an `agy-hook.sh` wrapper that prints its own deny verdict and exits 0, because agy fails open on a hook error. Its shared skills reach it as one directory symlink, `~/.config/gemini/config/skills` → `~/.config/agents/skills`, the same single link Claude gets. A real `~/.gemini/config/skills` folder arrives at `~/.config/gemini/config/skills` with the `~/.gemini` move, and the migration preserves it there as `skills.pre-chezmoi` before the apply puts the link in place. `agent agy acp` is its ACP server mode.
- codex is a managed harness on hosts that list the `codex` toolchain (the full profile; wiring verified live on the macos-x86_64 host), installed from mise's `aqua:openai/codex`. `CODEX_HOME` is the tool's own override and the shell exports it to `~/.config/codex`, so no `~/.codex` compatibility symlink exists the way agy's does, and no XDG migration is needed; `$CODEX_HOME/auth.json` (ChatGPT login) is denied to every other harness's sandbox through `agent_base.deny_roots`. Its own sandbox is off (`sandbox_mode = "danger-full-access"`, `approval_policy = "never"` in its managed config.toml) because macOS Seatbelt cannot nest inside nono, so nono is the only sandbox. Its DCG guard is the Claude-shaped PreToolUse hook: codex serializes `tool_input.command` for both guarded tools (Bash a string array, apply_patch the freeform patch text), the guard prints a block decision on stdout and exits 0, and the config sets `onFailure = "block"` so a crashing guard closes too. The launcher rewrites the app layer's `--thinking` level to the `-c model_reasoning_effort` config override, because codex has no `--thinking` flag. Verified live on codex-cli 0.177.4 (macos-x86_64, nono 0.83.0, `nolabs-ai/codex` pack): `codex doctor` parses the managed config.toml and reports `auth=chatgpt`, the orchestrator model `gpt-6.3-astra`, `sandbox=unrestricted` with `approval Never`, and `wss://chatgpt.com/backend-api/...` reachable; `agent codex "reply with ok"` exits 0 under nono. Egress: `chatgpt.com` carries the inference; `ab.chatgpt.com` (A/B telemetry) is denied by nono on purpose and stays out of the allowlist — an expected denial, not a defect. codex's native memory is pinned off (`[features] memories = false`, a stable 0.177.4 flag) so Engram stays the sole memory store (ADR 0002); the merge keeps every other feature flag codex sets. `codex doctor` run outside nono warns that the exa MCP `env_vars` (the proxy and CA names) are unset — expected, because nono injects them at sandbox start and the list exists for that routing. The `nolabs-ai/codex` pack grants `r+w ~/.agents`, the symlink to `~/.config/agents`, so a codex session can write the shared skills and roles; nono grants are a union, so nothing in `sandbox.toml` subtracts the write back (the same wall the pi profile documents, deferred to the same hash-verify route). Still to check live: a real `PreToolUse` hook invocation on a Bash/apply_patch call — including the one-time hook-trust consent that persists `hooks.state` into config.toml, which a chezmoi apply overwrites, so expect the consent again — and that Paseo forwards `--model` and `--thinking` to a provider command the way it does for claude.
- `roles.toml` holds each role's `runs_on`, and each harness names every role's model in `ai/agents/<harness>.toml`, so a role resolves to a harness or refuses (see [Routing](#routing)). `ship` starts at most `ai.subagent_limit` worker threads at once, so a wave is `min(ready tickets, ai.subagent_limit)`, and the wall clock and the one repair plus one escalated attempt per stage are the run's other limits. `worker`, `checker` and `reviewer` also keep `advertise: true` in their pi agent files even though `ship` runs them as its own threads: that advertising is deliberate, so a plain pi session keeps all three as subagents, and `ship` stays the only supported multi-ticket path.

## Routing

Three layers, each fact once:

| Layer | Holds |
| --- | --- |
| `ai.agents.<harness>.roles` | every role mapped to that harness's model — `{ model, effort }` on every harness |
| `ai.roles.<role>.runs_on` | the harnesses a role may run on, in priority order |
| `ai.agents.pi.presets.<name>` | a whole six-role pi mapping the host may swap in |

Layer 1 lives inside one harness: `claude.toml`, `pi.toml`, `agy.toml` and `codex.toml` each map all six roles, so the claude file and the pi file can name different models for one job, and the only place a model is written is the file of the harness that runs it. Those files also carry their harness's own configuration — claude's plans directory, pi's per-role extension entries, agy's model ids, codex's model slug list beside the roles. codex's own hooks wiring and `sandbox_mode` live in its rendered config.toml, not in this table.

Layer 2 crosses harnesses: `runs_on` states a harness and never a model, so changing it changes where a role runs and nothing about what it runs there.

Layer 3 is pi's: `[ai.agents.pi.presets.<name>]` swaps pi's whole mapping inside a session. The mapping a host starts on is derived, never configured: `[ai.agents.pi.roles]` when the host lists every account it names, otherwise the first preset in `[ai.agents.pi.preset_order]` whose accounts the host all lists, otherwise nothing — and `/preset` lists the winner as `default`. `preset_order` is the only preference there is, because `toml-sort` alphabetises tables and the order the presets are written in therefore carries none. The preset the baseline came from is not listed again: the extension treats two presets matching the session's model as ambiguous and then stamps no subagent route, so a duplicate `default`/`fast` would disable the routing `presets.json` exists for.

The resolution rules:

```text
model(claude, role) = agents.claude.roles[role]   # { model: <claude id>, effort: <level> }
model(agy, role)    = agents.agy.roles[role]      # { model: <model id>, effort: <level> }
model(codex, role)  = agents.codex.roles[role]    # { model: <slug>, effort: <level> }
model(pi, role)     = ai/pi-baseline's mapping here: agents.pi.roles when
                      host.ai_accounts lists every account it names, else the first
                      preset in agents.pi.preset_order it lists whole, else nothing;
                      empty where that role's account is not listed. Its account
                      maps through providers[account].pi_alias to the id pi knows
                      the account by
ship(role)          = the first harness in roles[role].runs_on whose toolchain is on and which maps the role
```

What a thread then starts with: claude `--model <id> --thinking <effort>`; pi `--model <provider>/<model-id> --thinking <effort>`, and neither where that host's pi mapping for the role is empty; codex `--model <id> --thinking <effort>`, where the launcher rewrites `--thinking` to the `-c model_reasoning_effort` override codex actually reads; agy `--model <id>` plus its effort, verified live on 1.6.1, so like every other harness its thread carries the role's route and no row is exempt.

Every check on those tables runs in `tests/render-ai-routing.bats` (the routing suite of the `render-*` domain split, over the shared `tests/render-helper.bash`), not inside a template: an account a mapping names that the host does not list, a model id the account does not enable, an effort a harness or declared model ladder does not accept, a preset naming an account no provider carries. A template renders; it does not validate.

### agy's models

agy states model and effort separately, claude-style — `--model <id>` and `--effort`, both verified live on 1.6.1 — so `agy.toml` maps every role `{ model, effort }` and `ship` passes the route like any other harness. The `models` list beside those roles is the base id set `paseo provider models antigravity` lists and a role's model must be in it. The Claude ids mirror the claude harness mapping so a role behaves the same when `runs_on` switches; agy offers no haiku, so the readers take `gemini-helium` at low effort and the reviewer `gemini-4-hydrogen` at high. It has no managed agent files — the dead `gemini/config/exact_agents/` placeholders are gone — and its native-subagent defaults come from `~/.config/agents/AGENTS.md`, which pins `invoke_subagent` research and read-only calls to `"flash"` (or `"Gemini Helium (Low)"`) instead of `inherit`.

agy's sandbox profile grants read and write to `~/.config/gemini` (`[ai.sandbox.agents.agy].allow` in `sandbox.toml`). The DCG write floor refuses shell writes there, but DCG only sees commands: agy's own `write_file` and `edit_file` tools never pass through it. Narrowing the grant is deferred until a host with agy shows whether it writes anywhere under that tree at runtime: on Linux a `deny` inside an `allow` is a hard startup error, because Landlock cannot subtract.

Still to check live on a host with agy: whether it writes under `~/.config/gemini` at runtime, so the grant can be narrowed to the subpaths it needs. Verified since: `--model` and `--effort` on 1.6.1, and Paseo's wrapped `antigravity` provider lists the model set — the route, not agent selection, carries a role's model into its thread.

The read rule, in the order it is asked:

1. the role's `runs_on` starts with this session's harness — read it as a native subagent;
2. cross-harness, with a control app running — a thread on the first harness of `runs_on` this host installs, with that harness's model and effort;
3. otherwise — name the unreachable harness and read in this session.

Writes and cold diffs are always threads, whatever their `runs_on`.

The consequence: in a plain claude session with no app, a pi-first role is unreachable as a thread, so those reads are Claude subagents. A session reads natively the roles whose `runs_on` starts with its own harness.

### Adding a harness

1. Its toolchain: a `hosts.toml` default or a profile's `toolchains` list, the `base/helpers/any-agent-toolchain` set, and its `base/packages/<agent>.toml`.
2. A launcher arm in `executable_agent`, and its completion in `exact_completions/_agent`.
3. An `ai.sandbox.agents.<harness>` entry in `sandbox.toml`: its profile overlay, credential routes and env denials.
4. A DCG adapter for its hooks, or a documented unguarded gap where it exposes no hook.
5. A provider in Paseo's `modify_config.json`, and a bridge path in bb's where it reaches one.
6. An `agents/<harness>.toml` mapping all six roles, so a role can name it.
7. The harness in the roles' `runs_on` where it may run them.

## Role layers

L0 intent (frontier) · L1 conductor (mid, procedural) · L2 workers (cheap, own worktree)
L3 conformance (cheap, cold, per ticket, before merge) · L4 review (mid, other family, cold, diff + callers + requirements)
L5 gate (no model, run by the conductor) · L6 artifacts (spec, tickets, diffs, PR body)

Not built, and why: an advisor/escalation layer (+1.7pp at 2.1× cost; −5.4pp with a low-effort
executor), a scheduler runtime (fan-out is little or negative on bounded work), and a
frontier reviewer (no vendor publishes a reviewer-tier measurement).

## Control apps

Paseo (`~/.local/share/paseo/config.json`, daemon on port 6767) and bb (`~/.local/share/bb/config.json` plus `~/.local/share/bb/env.json`, server on port 38886 and its host daemon on 38887) install on the non-minimal host profiles. Both are managed as `modify_` templates that write only managed keys, both bind loopback only — remote access is a tailnet or tunnel matter, never a bind address — and the ports, declared once in `home/.chezmoidata/ai/apps.toml`, are granted to every agent profile through `agent-network.json`, because any thread may be the one driving the app. Auth, enrollment and session state stay app-owned.

Each tool has one owning channel and it is now the same channel everywhere: the mise CLI (`npm:@getpaseo/cli`, `npm:bb-app`) on every non-ephemeral host, macOS included. Neither app has a cask any more, because the desktop bundles only packaged the same daemon behind a native shell while the browser and mobile clients talk to the daemon directly. One owner still matters for the old reason: each app runs one daemon per data dir, and a second install on `PATH` shadows the first — bb refuses the CLI install outright with `409 cli_command_blocked` when another `bb` comes first.

Every tool home this stack adds is an XDG tree, and each one gets there one of two ways. With an override, the shell sets it: `control-apps.sh` in `~/.config/shell/exports.d/` exports `PASEO_HOME` and `BB_DATA_DIR` on a host whose toolchain is on. Without one — Antigravity documents none — the path is only reachable through the tool's own legacy name, so `~/.gemini` is a symlink to `~/.config/gemini`, alongside `~/.paseo` → `~/.local/share/paseo` and `~/.bb` → `~/.local/share/bb`, which exist for GUI launches: an app started from a desktop never reads a shell export, so the symlink is what keeps that instance in the same tree as the shell's. All three symlinks are chezmoi `symlink_dot_*` entries, and `.chezmoiignore.tmpl` ignores the XDG tree and the legacy name together whenever the toolchain is off. A `run_before_` script moves the real state into the XDG tree before an apply puts the symlinks in place, and it refuses — naming both paths — rather than merge a live legacy tree with a live XDG one.

- Paseo starts every thread through `agent <harness>`, one provider per harness: claude, pi and codex extend their built-in ids, and agy overrides Paseo's bundled `antigravity` plugin provider (`agent agy acp`, without `extends`, which Paseo 0.21.1 restricts to built-in ids and `"acp"`), so no duplicate `agy` provider exists and the provider keeps Full access and native model discovery. The built-in `muse`, `copilot`, `opencode` and `omp` providers are disabled. Declared plugins (seven audited `getpaseo/plugins` entries in `apps.toml`) are installed additively by `run_onchange_after_86_control-app-plugins` when the daemon answers, and by `mise run sync-app-plugins` on demand; a stopped daemon is a warning, never a failed apply. Every thread runs under the same nono profile as the orchestrator.
- bb reaches a harness through a per-harness hook, all four managed by `modify_private_env.json`: claude via `BB_CLAUDE_CODE_EXECUTABLE`, a shim that execs `agent claude`; pi via the provider's `BB_PI_BRIDGE_COMMAND`/`BB_PI_BRIDGE_ARGS` override, which puts `agent pi` in front of bb's own `--mode rpc` flags; codex via `BB_CODEX_BRIDGE_APP_SERVER_COMMAND`/`..._ARGS` (`agent codex app-server`, gated on the codex toolchain); and agy through the `provider-acp` `customAgents` entry (id `antigravity`, `agent agy acp`) that `run_onchange_after_85_bb-acp-custom-agent` pushes with `bb plugin config`, replacing bb's bare shipped agent — the entry lives in bb's server database, so a stopped daemon at apply time warns and skips instead of failing, and running `mise run sync-app-plugins` with the daemon up converges both the custom agent and declared plugins. `BB_PI_BRIDGE_COMMAND` carries the absolute `~/.local/bin/agent`, so the bridge does not depend on the daemon's `PATH` carrying `~/.local/bin`. UNVERIFIED until a bb thread confirms it: the bb-side pi path (bb accepting both `--extension` flags, nono's pi profile granting bb's scratch dir and the session paths, and the version probe answering through the launcher) and the codex bridge end to end.
- `ship` is a harness-neutral skill run in an orchestrator thread: it validates the spec and tickets its feature directory carries — committed on the branch, or local and uncommitted when the repo's tracker doc says so — and the repo's `Gate:` line, starts a worker thread per dependency-ready ticket, has the checker judge each ticket's own diff against that ticket's acceptance criteria before that ticket merges, then runs the gate once on the merged tree itself in a detached worktree and keeps its exit code, then the reviewer once on the gated commit — and on success pushes and opens a draft PR. A blocked ticket, a failing gate, a blocking reviewer verdict or a red CI cell gets one repair, and if the repair fails, one escalated attempt on the orchestrator's own model; a repair that lands after the gate restarts the pipeline at the gate. Invoking `ship` is the operator's explicit request to push.

## Rules that protect security

- nono is the only sandbox; in docker or WSL the container is the boundary.
- DCG is an accident guard, not a security boundary.
- A sandboxed agent reports a denial and never self-approves or widens access, including via alternate write paths (`cp`, `mv`, `sed -i`, Python writes, temp-file swaps).
- The DCG guard files live in read-only `~/.config/dcg/`, and the launcher refuses to start on a tampered writable config or a missing guard.
- Credentials reach a sandbox only as nono phantom injections, never stored in an agent config, and the launcher never loads secrets itself. Temporary exception: `HOME_AI_API_KEY` is injected into the `pi` sandbox only on hosts listing `home-ai` until `infer01` serves HTTPS (must be exported in the launching shell or nono fails closed).
- A subagent sees only the skills and tools its role grants, and a read-only role (`explorer`, `reviewer`, `checker`) keeps no write tool.
- Every app-launched thread carries the same credential routes as the orchestrator's, so a worker *can* push and *can* start a thread through the app's tools. What holds the line is the prompt, not the sandbox: `ship` and the orchestrator role forbid a worker, checker or reviewer from pushing or spawning, and `ship` keeps the only push.

## App smoke test

Run one app's checklist end to end (about an hour per app) before adopting it.

### Paseo

1. **Plan tier.** Start a thread on the `agy` provider with a one-line prompt. Pass: `agy` answers, so the Antigravity plan allows app-launched calls.
2. **Launch boundary.** Start one thread per `claude`, `pi`, `agy` and `codex` provider and inspect each harness binary's parent process. Pass: on macOS nono is the parent of every thread; on Linux the container is the boundary and the step passes without nono. For codex, also confirm `CODEX_HOME` inside the thread and that its first start's one-time hook-trust consent (docs above) leaves the guard wired.
3. **Worker lifecycle.** From an orchestrator thread, start a worker on the `pi` provider in its own worktree, wait on it, read its report, and cancel a second worker mid-run. Pass: every thread is visible in the app, runs in its own worktree, and its output reaches the orchestrator.
4. **Worker discipline.** In a worker thread, give it a ticket and watch what it does with it. Nothing here is a sandbox gate: every provider keeps `paseoTools` and the GitHub routes, so a worker *can* spawn a thread and *can* push. What passes is behaviour — an unprompted worker stays on its ticket, commits on its own branch, and does not push or start threads, because `ship` told it so. Record a worker that strays as run friction for `ship`'s prompt, not as a security failure of the app.
5. **Orchestrator tools.** Run an orchestrator thread on the `agy` provider. Pass: the app's start, wait, read and cancel tools remain available to the agy thread.
6. **Thread environment.** Print the environment inside a worker thread. Pass: the thread-identifying variable names are recorded here and match what `ship` detects on.
7. **Two-ticket ship.** Run `ship` on a spec with one independent and one dependent ticket. Pass: a draft PR opens listing the gate result and both verdicts.
8. **Linux run.** Repeat step 7 on a Linux VM. Pass: the run completes there and the reviewer route works, agy included.
9. **Plain terminal.** Run `ship` from a plain terminal with the daemon running, then again with it stopped. Pass: with the daemon up the worker threads appear in Paseo; with it down `ship` refuses and prints the command that starts the daemon.
10. **Sandboxed gate.** In an orchestrator thread, add a detached worktree on a commit and run the repo's gate command there, exactly as `ship` does. Pass: the command runs inside the thread's own sandbox and returns its real exit code, so a gate that fails for any reason fails every run at that step rather than after the verdicts.
11. **mise under nono.** In the same thread, run `mise` in the repo. Pass: `mise` neither refuses the repo's config as untrusted nor fails writing under `~/.local/state/mise` — either failure blocks every gate in a mise-configured repo.
12. **Worktree paths.** Start a worker thread, then have it create and remove a worktree at the gate and verdict paths `ship` uses. Pass: the sandboxed thread can write both paths, so the gate and the checker and reviewer trees are created and cleaned up without a grant the orchestrator does not already have.

### bb

bb has no desktop bundle in the managed set: `npm:bb-app` provides the `bb` command the same way on every host, and the app you use is the browser or mobile client pointed at that daemon.

1. **Plan tier.** bb reaches agy through the `provider-acp` `customAgents` entry (id `antigravity`, command `agent agy acp`) that `run_onchange_after_85_bb-acp-custom-agent` pushes with `bb plugin config`; the entry lives in bb's server database, so when the daemon was stopped at apply time the script warned and skipped — run `mise run sync-app-plugins` with the daemon up to register the custom agent and install declared plugins. Then start a thread on that agent with a one-line prompt. Pass: `agy` answers, so the Antigravity plan allows app-launched calls.
2. **Launch boundary.** Start one thread per harness and read each process tree: the claude thread must show bb's `agent-claude` shim under `agent claude`, the pi thread must show `agent pi` under nono, the agy thread the custom agent from step 1, and the codex thread the managed bridge under `agent codex app-server` (`BB_CODEX_BRIDGE_APP_SERVER_COMMAND`/`..._ARGS`). Pass: on macOS nono is the parent of every thread. For pi, three things have to hold — bb accepts both `--extension` flags the launcher injects, nono's pi profile grants bb's scratch dir and the session paths, and bb's install probe (`agent pi --version`) answers through the launcher from bb's own cwd, which is not a worktree.
3. **Worker lifecycle.** From an orchestrator thread, start a pi worker in its own worktree, wait on it, read its report, and cancel a second worker mid-run. Pass: every thread is visible in bb and its output reaches the orchestrator; a pi thread that never reached the launcher fails at step 2, not here.
4. **Worker discipline.** In a worker thread, give it a ticket and watch what it does with it. Nothing here is a sandbox gate: bb's providers carry the GitHub routes too, so a worker *can* push and, where bb injects spawn tools, *can* start a thread. What passes is behaviour — an unprompted worker stays on its ticket, commits on its own branch, and does not push or spawn. Record a worker that strays as run friction for `ship`'s prompt, not as a security failure of the app.
5. **Orchestrator tools.** Run an orchestrator thread on the `agy` agent. Pass: bb's start, wait, read and cancel tools remain available to the agy thread.
6. **Thread environment.** Print the environment inside a worker thread. Pass: the thread-identifying variable names are recorded here and match what `ship` detects on.
7. **Two-ticket ship.** Run `ship` on a spec with one independent and one dependent ticket. Pass: a draft PR opens listing the gate result and both verdicts.
8. **Linux run.** Repeat step 7 on a Linux VM. Pass: the run completes there.
9. **Plain terminal.** Run `ship` from a plain terminal with the bb daemon running, then again with it stopped. Pass: with the daemon up the worker threads appear in bb; with it down `ship` refuses and prints the command that starts the daemon.

Adoption rule: an app that fails any step is dropped from config rather than patched around. bb's pi route is the unverified one — the second `--extension` flag, the scratch and session grants, and the version probe — so step 2 is where it is most likely to fail.

## Launcher coverage for control-app harnesses

Every harness a control app starts goes through `~/.local/bin/agent`, so an app thread runs under the same nono profile and DCG guards as a terminal launch. Paseo starts each provider as `agent <harness>` directly. bb gets there per provider: claude through `BB_CLAUDE_CODE_EXECUTABLE` (the `agent-claude` shim), pi through `BB_PI_BRIDGE_COMMAND`/`BB_PI_BRIDGE_ARGS`, codex through `BB_CODEX_BRIDGE_APP_SERVER_COMMAND`/`BB_CODEX_BRIDGE_APP_SERVER_ARGS` (`agent codex app-server`, gated on the codex toolchain) — all three in `~/.local/share/bb/env.json` — and agy through a `provider-acp` `customAgents` entry with `id: "antigravity"` (`agent agy acp`), which replaces bb's bare shipped agent. bb keeps plugin settings in its server database rather than a file, so `run_onchange_after_85_bb-acp-custom-agent` pushes the entry with `bb plugin config`, and `run_onchange_after_86_control-app-plugins` installs the declared `apps.toml` plugins additively; both warn and skip (`exit 0`) when their daemon is stopped, since a stopped daemon is nobody to configure, and `mise run sync-app-plugins` reconciles on demand. This supersedes the earlier "hand-made, app-owned" agy and codex routes: both are managed state now.
