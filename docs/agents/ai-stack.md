# AI agents, sandbox and launcher

Read this before editing `home/.chezmoidata/ai/**`, `home/.chezmoitemplates/base/ai/**`, either agent config root (`claude`, `pi`), nono or DCG files, AI `run_onchange` scripts, or `home/private_dot_local/exact_bin/executable_{agent,agent-ssh,llm}`.

| To change | Edit |
| --- | --- |
| The shared roster (`orchestrator`, `explorer`, `researcher`, `worker`, `reviewer`) | `home/.chezmoidata/ai/roles.toml` plus `home/.chezmoitemplates/ai/roles/<role>.md`; renders `exact_pi/exact_agent/exact_agents/` and `claude/exact_agents/` |
| A role's tools, skills, model or effort | the tool list is literal in each harness agent file (`claude/exact_agents/`, `exact_pi/exact_agent/exact_agents/`); `roles.toml` holds its description, skills, MCPs, permission, and Claude's model/effort |
| Provider models, presets, per-account routes | `home/.chezmoidata/ai/models.toml`; a host lists the accounts it uses in its `ai_accounts`, and each account's preset maps every role to one `provider/model:thinking` route |
| The MCP server catalog | `home/.chezmoidata/ai/mcp.toml` |
| The sandbox overlay (relocated paths, credential routes, env deny globs) | `home/.chezmoidata/ai/sandbox.toml` — plain TOML, no template directives |
| The egress allowlist | `home/.chezmoidata/ai/sandbox.toml`; its header holds the rules |
| A nono profile | `home/private_dot_config/nono/exact_profiles/<agent>.json.tmpl` over `base/ai/sandbox/render-profile`; it extends the upstream `nolabs-ai/<agent>` pack that `run_onchange_after_84_pull-nono-packs` refreshes |
| A DCG rule, pack, or guard hook | `home/private_dot_config/exact_dcg/` (`guard-core.mjs`, `claude-guard.mjs`, `claude-hook.sh`, `pi-guard.ts`, `packs/`, `config.toml`, `claude-settings.json.tmpl`) |
| The launcher | `home/private_dot_local/exact_bin/executable_agent`; a new agent also touches `.chezmoi.yaml.tmpl`, `base/helpers/any-agent-toolchain`, `home/.chezmoiignore.tmpl`, the nono pack loop in `.mise/tasks/update`, `base/packages/<agent>.toml`, a `sandbox.toml` agent entry, and `exact_zsh/exact_completions/_agent` |
| A harness's own settings or config | `home/.chezmoitemplates/ai/claude/settings.json` and the shared `ai/pi/settings.json`, merged by the matching `modify_` script; the account-dependent keys and auth entries are derived from the host's `ai_accounts` and that account's catalog entry in `home/.chezmoidata/ai/models.toml` |
| Shared skills and their upstream sources | `home/.chezmoidata/ai/libraries.toml`, turned into `.config/agents/skills/<name>` externals by `home/.chezmoiexternals/ai.toml.tmpl` |
| The local model catalog or a host's served model | `home/.chezmoidata/ai/models.toml` (`[ai.local]`, one entry per model with both engine artifacts) and the host's `llm_model` in `hosts.toml`; `llm` serves, pulls and benchmarks that model, rendering `local-llm/config.json` and `llama.cpp/models.ini` |

- `agent <harness>` runs `nono run --profile <harness>`; `--no-sandbox` skips nono for debugging while DCG stays on. Worktrees are `wt`'s business: create the lane, then launch the agent from it.

## Rules that protect security

- nono is the only sandbox; in docker or WSL the container is the boundary.
- DCG is an accident guard, not a security boundary.
- A sandboxed agent reports a denial and never self-approves or widens access, including via alternate write paths (`cp`, `mv`, `sed -i`, Python writes, temp-file swaps).
- The DCG guard files live in read-only `~/.config/dcg/`, and the launcher refuses to start on a tampered writable config or a missing guard.
- Credentials reach a sandbox only as nono phantom injections, never stored in an agent config, and the launcher never loads secrets itself. `HOME_AI_API_KEY` is the one temporary exception: the real key reaches the `pi` sandbox only, on hosts whose `ai_accounts` lists `home-ai` — never Claude or another agent, never a host that does not list it, never another `*_KEY` — and it only opens the home inference endpoint. Once `infer01` serves HTTPS that exemption becomes a nono credential route; until then the key must be exported in the launching shell, because nono fails the launch rather than starting keyless.
- A subagent sees only the skills and tools its role grants, and a read-only role (`explorer`, `reviewer`) keeps no write tool.
