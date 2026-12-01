# Architecture

Structural map of this [chezmoi](https://www.chezmoi.io/) repository (`home/` is the source root via `.chezmoiroot`). For authoring rules and policies, see [AGENTS.md](AGENTS.md) and `docs/agents/`.

## Directory Map

| Path | Responsibility |
| --- | --- |
| `home/.chezmoi.yaml.tmpl` | Interactive/headless host config (`host.*`, `toolchains.*`, `secrets.age`) |
| `home/.chezmoidata/` | Flat domain TOML (`ai/`, `brew.toml`, `editors.toml`, `repositories.toml`) and layered package catalogs (`base/packages/`, `os/<distro>/packages.toml`) |
| `home/.chezmoiexternals/` | Centralized external archives/repos (`fonts.toml.tmpl`, `themes.toml.tmpl`, `ai.toml.tmpl`, `zsh.toml.tmpl`) |
| `home/.chezmoitemplates/` | Shared partials: `base/packages/` selector DSL, `base/ai/parse-route`, `base/ai/roles/` (per-role prompt blocks), `base/ai/prompt/` (conduct core, `role-<role>.md`, `paseo-addendum.md`), `base/ai/agents/{pi,claude}/` role renderers + `resolve-subagent-limit`, `base/ai/sandbox/render-profile`, `base/editors/vscode-settings`, `os/<distro>/install`, `os/<distro>/bootstrap` (not on Arch), `os/darwin/brewfile` |
| `home/.chezmoiscripts/` | Ordered scripts: `before/` -> `common/` (incl. editor extensions) -> `os/<distro>/` -> `toolchains/`; `os/<distro>/.init.sh` is the read-source-state pre-hook |
| `home/private_dot_config/` | XDG configs (`shell` — exports orchestrator, `exports.d/`, shared `interactive.sh`, `aliases.sh`, `functions.sh`, `functions.d/`; `bash` — bash config; `zsh` — plain zsh orchestrator, `conf.d/` modules, `abbreviations`, `completions/`; `carapace/exact_specs/` — user completion specs; `tmux`, `git`, `nvim`, `claude`, `pi`, `dcg`, `nono`, `local-llm`, `skypilot`, etc.) |
| `home/private_dot_config/exact_agents/`, `home/private_dot_local/share/agents/` | The shared agent contract: `~/.config/agents/AGENTS.md` (conduct core) and `roles.json` (the launcher's role lookup table); `~/.local/share/agents/skills/` (skill library, installed by `home/.chezmoiexternals/ai.toml.tmpl`) and `roles/<role>/` — one folder per role with `settings.json`, `.claude/agents/<role>.md` and one `.claude/skills` link |
| `home/dot_paseo/`, `home/private_dot_config/cursor-agent/` | Paseo's config merge (`modify_config.json`) and the `sandbox-launch-wrap` plugin that wraps every Paseo terminal and setup command in `agent exec --tier worker`; `cursor-agent`'s config root (`~/.config/cursor-agent`) with its per-skill links and its `beforeShellExecution` DCG hook, reached through the `home/symlink_dot_cursor` compatibility symlink (`~/.cursor`) because the CLI hardcodes that path on macOS |
| `home/dot_bashrc`, `home/dot_bash_profile` | minimal bash stubs; delegate to `~/.config/bash/bashrc` and shared `shell/interactive.sh` |
| `home/private_dot_local/exact_bin/` | User CLIs: `agent`, `llm-serve`, `llm-pull`, `llm-bench` |
| `.mise/tasks/` | Repo mise script tasks (`apply`, `build-containers`, `deploy`, `docs-tools`, `lint`, `purge`, `test`, `update`); `check` and `setup` stay in `.mise.toml` |
| `tests/` | Repo-only Bats suites: `render.bats`, `packages.bats`, `ai.bats`, `config.bats` |
| `containers/` | Multi-arch Dockerfiles (`archlinux`, `fedora`, `ubuntu`) published by `ci-docker.yaml` |

## Apply Pipeline

```text
home/.chezmoi.yaml.tmpl      -> renders ~/.config/chezmoi/chezmoi.yaml
  |
  v
.chezmoiscripts/os/<distro>/.init.sh    -> read-source-state pre-hook
  |
  v
.chezmoiscripts/before/      -> OS bootstrap (MacPorts/Homebrew/apt/dnf/pacman)
  |
  v
home/* (files & modify_*)    -> renders configs, symlinks, externals
  |
  v
.chezmoiscripts/common/      -> mise tools, helm plugins, shell history move + init-cache wipe, bat cache, login shell
.chezmoiscripts/os/<distro>/ -> OS defaults, LaunchAgents, CA bundle
.chezmoiscripts/toolchains/  -> nono packs, omlx links, Java truststore
```

Gated paths are ignored via `home/.chezmoiignore.tmpl`; unconditionally retired paths are pruned via `home/.chezmoiremove.tmpl`.

## AI Stack Data Flow

- **Routing**: `home/.chezmoidata/ai/models.toml` defines ordered `"provider/model:thinking"` tier lists (`big`, `medium`, `oracle`, `small`, `visual`); `base/ai/parse-route` parses each spec for Pi and Claude.
- **Roles**: `home/.chezmoidata/ai/roles.toml` + `base/ai/roles/*` + `base/ai/prompt/` render each role (`orchestrator`, `explorer`, `researcher`, `worker`, `reviewer`) into pi role files and `~/.config/agents/roles.json`, the launcher's lookup table for `agent <harness> --role <role>`; a role is a launched session, not a native subagent.
- **Skills**: `home/.chezmoidata/ai/libraries.toml` + `home/.chezmoiexternals/ai.toml.tmpl` install every skill into `~/.local/share/agents/skills/`, and each harness is wired to it explicitly — absolute `--skill`/settings paths for pi, per-skill symlinks in `~/.config/claude/skills` and `~/.config/cursor-agent/skills` for the harnesses that read a folder.
- **Tiers**: `ai.sandbox.tiers` renders `<harness>-orchestrator|worker|readonly` nono profiles (`base/ai/sandbox/render-profile`); only the orchestrator tier opens the Paseo daemon port and the GitHub credential routes, and `agent exec --tier <tier> -- <cmd>` runs a plain command inside one.
- **Paseo**: `home/.chezmoidata/ai/paseo.toml` curates the `(harness, role)` pairs and `home/dot_paseo/modify_config.json` turns each into a provider whose command is the launcher with `--role`, so Paseo is the only multi-agent control plane and no session launches outside the launcher.
- **Guardrails**: `home/private_dot_config/exact_dcg/guard-core.mjs` is the shared DCG evaluator (command + write-axis floors across both harnesses inside read-only `~/.config/dcg/`); `nono/exact_profiles/<agent>.json.tmpl` extends upstream `nolabs-ai/<agent>` packs with `ai/sandbox.toml` overlays.
- **Local LLM**: `local-llm/config.json.tmpl` selects the serving engine by platform (`omlx` on Apple Silicon, `llamacpp` elsewhere) for static `llm-serve`, `llm-pull`, and `llm-bench` via `jq`.

## Testing & CI

| Suite | Scope |
| --- | --- |
| `tests/render.bats` | TOML syntax, non-interactive init, AI cross-refs, personal/work renders, `modify_` merges, render matrix (OS/arch/profile), gopls gating, Colima, nono profiles & OAuth/write-protection invariants, role/`roles.json`/skill-library wiring, tier and Paseo renders |
| `tests/packages.bats` | Applied `mise` tools, aggregate CLI smoke, Intel MacPorts vs ARM Homebrew routing & Brewfile guardrails |
| `tests/ai.bats` | Shared symlinks, DCG hooks & write-axis floors, `agent` launcher (role launches, `exec --tier`, refusals), live `nono` sandbox |
| `tests/config.bats` | XDG dirs, git core defaults, POSIX/Zsh/bash syntax and shell behaviour (keybindings, abbreviations, starship prompt, carapace completions), `chezmoi data` |

GitHub Actions run `ci.yaml` (path-filtered PR/main gate dispatching `ci-host`/`ci-docker`), `lint.yaml` (`prek` + template rendering), `ci-host.yaml` (Ubuntu + macOS smoke/full), `ci-docker.yaml` (Arch/Fedora/Ubuntu Bats `docker-test` gating multi-arch image builds), `ci-wsl.yaml` (Ubuntu WSL), `ci-regression.yaml` (weekly full lane), and `security-scan.yaml` (Trivy on `main`).
