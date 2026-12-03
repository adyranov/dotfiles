# AI agents, sandbox and launcher

Read this before editing `home/.chezmoidata/ai/**`, `home/.chezmoitemplates/base/ai/**`, either agent config root (`claude`, `pi`), nono or DCG files, AI `run_onchange` scripts, or `home/private_dot_local/exact_bin/executable_{agent,agent-ssh,llm-*}`.

| To change | Edit |
| --- | --- |
| The shared roster (`orchestrator`, `explorer`, `researcher`, `worker`, `reviewer`) | `home/.chezmoidata/ai/roles.toml` plus `home/.chezmoitemplates/base/ai/roles/<role>`; renders `exact_pi/exact_agent/exact_agents/` and `claude/exact_agents/` |
| A role's tools, skills, or extension set | that role's `roles.toml` entry (`tool_sets` live in the same file) |
| Provider models, tiers, presets, per-profile routes | `home/.chezmoidata/ai/models.toml`; `base/ai/parse-route` parses each `provider/model:thinking` spec |
| The MCP server catalog | `home/.chezmoidata/ai/mcp.toml` |
| The sandbox overlay (relocated paths, credential routes, env deny globs) | `home/.chezmoidata/ai/sandbox.toml` — plain TOML, no template directives |
| The egress allowlist | `[ai.sandbox.allow_domain]` in `sandbox.toml`, rendered through `base/ai/sandbox/allow-domains` |
| A nono profile | `home/private_dot_config/nono/exact_profiles/<agent>.json.tmpl` over `base/ai/sandbox/render-profile`; it extends the upstream `nolabs-ai/<agent>` pack that `run_onchange_after_84_pull-nono-packs` refreshes |
| A DCG rule, pack, or guard hook | `home/private_dot_config/exact_dcg/` (`guard-core.mjs`, `claude-guard.mjs`, `pi-guard.ts`, `packs/`, `config.toml`, `claude-settings.json.tmpl`) |
| The launcher | `home/private_dot_local/exact_bin/executable_agent`; a new agent also touches `.chezmoi.yaml.tmpl`, `base/helpers/any-agent-toolchain`, `home/.chezmoiignore.tmpl`, the nono pack loop in `.mise/tasks/update`, `base/packages/<agent>.toml`, a `sandbox.toml` agent entry, and `exact_zsh/exact_completions/_agent` |
| A harness's own settings or config | `home/.chezmoidata/ai/agents/<harness>.toml` plus `exact_pi/exact_agent/modify_settings.json` / `claude/modify_settings.json` and `modify_private_dot_claude.json` |
| Shared skills and their upstream sources | `home/.chezmoidata/ai/libraries.toml`, turned into `.config/agents/skills/<name>` externals by `home/.chezmoiexternals/ai.toml.tmpl` |
| The local model server, served models, or benchmarks | `home/private_dot_config/local-llm/config.json.tmpl` and `llama.cpp/models.ini.tmpl`; `llm-serve`, `llm-pull`, and `llm-bench` read them via `jq` |

- `agent <harness>` runs `nono run --profile <harness>`; `agent <harness> -w [NAME]` runs the session in a worktrunk lane at `../<repo>.wt/NAME` on branch `wt/NAME`; `--no-sandbox` skips nono for debugging while DCG stays on.

## Rules that protect security

- nono is the only sandbox; in docker or WSL the container is the boundary.
- DCG is an accident guard, not a security boundary.
- A sandboxed agent reports a denial and never self-approves or widens access, including via alternate write paths (`cp`, `mv`, `sed -i`, Python writes, temp-file swaps).
- The DCG guard files live in read-only `~/.config/dcg/`, and the launcher refuses to start on a tampered writable config or a missing guard.
- Credentials reach a sandbox only as nono phantom injections, never stored in an agent config, and the launcher never loads secrets itself.
- Egress hosts are discovered from denials and added only in `sandbox.toml`, never guessed from what a tool mentions.
- A subagent sees only the skills and tools its role grants, and a read-only role (`explorer`, `reviewer`) keeps no write tool.
