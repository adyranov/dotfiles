# Dotfiles Toolkit

Opinionated macOS, Ubuntu, Fedora, Arch Linux, and WSL dotfiles managed by [chezmoi](https://www.chezmoi.io/).

## Quick Start

- **Bootstrap**: `curl -fsLS https://raw.githubusercontent.com/adyranov/dotfiles/main/install.sh | sh`
- **Existing chezmoi**: `chezmoi init --apply https://github.com/adyranov/dotfiles`
- **Preview changes**: `mise apply --dry-run` or `chezmoi diff`
- **Deploy (human-only)**: `mise deploy` (lint → apply → test; or `mise apply` alone)
- **Verify (read-only)**: `mise check` (lint → test; or `mise lint` / `mise test` individually)
- **Upgrade packages & tools**: `mise update`

### Try in Docker

Prebuilt multi-arch images are published to GHCR and Docker Hub:

- **GHCR**: `docker run --rm -it -e TERM -e COLORTERM ghcr.io/adyranov/dotfiles:<ubuntu|fedora|archlinux>`
- **Docker Hub**: `docker run --rm -it -e TERM -e COLORTERM adyranov/dotfiles:<ubuntu|fedora|archlinux>`

### Windows / WSL

1. Install Ubuntu 24.04 (PowerShell as Admin): `wsl --install -d Ubuntu-24.04`
2. Inside WSL: `sudo apt update && sudo apt install -y curl git zsh`
3. Clone and apply: `git clone https://github.com/adyranov/dotfiles && cd dotfiles && ./install.sh`
4. Validate: `mise run test`

### Another person's machine

1. Install with `install.sh` — `./install.sh` in a clone (your fork, once you have one) or the bootstrap line above — and answer the prompts: the profile, then your name and email.
2. Registering is optional: an unregistered machine installs free float. Fork the repo and register the machine with `mise run host-id` — paste the printed `[hosts.<key>]` entry into `home/.chezmoidata/hosts.toml` — only when you want that machine's setup tracked in git.

## Configuration & Toolchains

`chezmoi init` auto-detects the host OS, arch, and type: detection distinguishes containers (`ephemeral`) and WSL (`wsl`), and every other host is `desktop`. A machine registered in `home/.chezmoidata/hosts.toml` applies its entry with no prompts, and its entry names its profile; the OS, arch, and distro come from detection through `home/.chezmoidata/distros.toml`. Every other machine runs free float and picks a profile: the `PROFILE` env var, else the profile its config already names (a re-init keeps it), else an interactive prompt, else `minimal`. A profile sets the AI accounts, the personal apps, the corporate CA, `restricted`, and the toolchains:

| Toolchain | Scope |
| --- | --- |
| `ai` | Shared AI routing, skills, nono/DCG guardrails, local LLM tools, SkyPilot (Lambda, RunPod, Vast) |
| `agy`, `claude`, `codex`, `pi` | Individual AI coding harnesses (any implies `ai`) |
| `cloud`, `docker`, `iac`, `kubernetes` | Cloud CLIs, Docker/Colima, OpenTofu/Terragrunt/sops, kubectl/helm/k9s (macOS Colima runs built-in k3s with Traefik) |
| `golang`, `java`, `node`, `python`, `rust` | Language runtimes and tooling via `mise` |
| `extra` | Optional desktop/media/utility packages |

Setup notes:

- Requires chezmoi 2.75.0 or newer (`.chezmoiversion`).
- Register a machine with `mise run host-id`: it prints the host key and a ready-to-paste `[hosts.<key>]` entry for `home/.chezmoidata/hosts.toml`. Identity and GPG ids come from the profile's `[identity]` table (name and email are prompted at init when it has none), and age decryption is on exactly when that profile ships `key.txt.age` — neither `minimal` nor `full` does.
- Profiles ship in `home/.profiles/` and set the AI accounts, personal apps, corporate CA, `restricted`, and toolchains as a unit: `minimal` is core toolchains only with no accounts or personal apps, `full` has every account, app and toolchain. Both are keyless (no `key.txt.age`). Install non-interactively with `PROFILE=<name> ./install.sh`; without a terminal and without `PROFILE`, a machine that already has a profile keeps it, and a machine with no profile uses `minimal`.
- Add a profile in your fork: a folder under `home/.profiles/` holding `profile.toml`, then name it from a `[hosts.<key>]` entry (`profile = "<name>"`) or with `PROFILE=<name>`.
- Some toolchains pull in others: `kubernetes` enables `docker`, `ai` enables `node` and `python`, and any agent enables `ai`.
- Intel macOS takes its package layer from MacPorts by detection; install MacPorts first on non-interactive or restricted hosts.
- An existing Colima VM must be recreated (`colima delete && colima start`) to pick up Colima template changes.

Declarative data lives in flat TOML files under `home/.chezmoidata/`:

- `ai/models.toml` — the AI account catalog (each account's models, tuning, packages, auth reference, and endpoint), the local serving catalog, and `account_order`
- `ai/roles.toml` — shared orchestrator + worker roster (`explorer`, `researcher`, `worker`, `checker`, `reviewer`)
- `ai/mcp.toml`, `ai/libraries.toml`, `ai/sandbox.toml`, `ai/agents/*.toml` — MCP servers, skills, nono overlays, per-harness settings
- `hosts.toml` — toolchain defaults, and one entry per registered machine naming its profile
- `distros.toml` — a supported OS's family, scripts dir, package layers and native manager
- `brew.toml`, `repositories.toml`, `base/packages/*.toml` — packages and Linux APT/DNF repos

## AI Coding Stack

Launch any enabled harness through the unified sandboxed wrapper:

```sh
agent claude   # alias: agent cc  (Claude Code; ~/.config/claude)
agent pi       # Pi; ~/.config/pi/agent
agent agy      # Antigravity CLI; ~/.config/gemini
agent codex    # Codex CLI; ~/.config/codex (CODEX_HOME)
```

- **Sandboxing**: `agent <harness>` runs interactive sessions under **nono**. On macOS, every Claude Code session not launched via `agent` (including terminal `claude`) uses Claude's built-in sandbox, which still allows unsandboxed commands, so it is weaker containment than nono. Linux containers (`host.type == "ephemeral"`) rely on the container itself.
- **Launcher limits**: `agent` refuses `$HOME`, `/`, and paths outside a git worktree. `--no-sandbox` keeps DCG but passes real credentials. For a separate working tree use `wt`; no harness gets a native worktree flag.
- **SSH reach**: `agent-ssh <host> [host...]` runs in your terminal, opens or reuses an SSH control master per host, and prints only the socket paths; pasting a path into an agent session gives that session that host. `agent-ssh --list` shows every host currently shared, `agent-ssh --close <host>` revokes one, `agent-ssh --close --all` stops everything, and an untouched master expires after its `ControlPersist` window (10m by default).
- **Pi hands-on session**: `agent pi` starts manager-mode (no `edit`/`write`); run `pi --tools +edit,+write` when a session must edit files (`+name` adds to the default selection; plain names would replace it).
- **Pi presets**: `/preset <name>` switches the session's model and thinking level and applies that preset's per-role routes to later subagent launches that name no model.
- **Agent keys**: DeepSeek, OpenRouter, `opencode-zen`/`opencode-go`, Brave Search, and GitHub keys are plain env vars inherited by `agent` (the wrapper never loads secrets). Suggested layout: `~/src/.envrc` for LLM/Brave keys (agent-only, spend-capped) and `~/src/<org>/.envrc` with `source_up` plus a fine-grained per-org `GITHUB_TOKEN` (90-day expiry, no admin/secrets/gists); keep secrets out of repo-level `.envrc`. Orca/T3 must pass these vars from their own config or start from a direnv-loaded shell. nono strips them and agents see phantoms.
- **Destructive-command guard**: **DCG** (`dcg`) guards commands and file writes in every harness. Approve exceptions with `dcg allow <rule> --reason …`.
- **Shared contract**: `~/.config/agents/AGENTS.md`, `~/.config/agents/skills/`, `roles.toml`, and `mcp.toml` stay uniform across every harness. Subscription Opus runs only in Claude Code.
- **Claude migration**: with the `claude` toolchain on, apply moves `~/.claude` into `~/.config/claude` (state to `~/.local/state/claude`, plugins to `~/.local/share/claude/plugins`) and leaves `~/.claude` as a symlink. It aborts if `~/.claude/skills` or `~/.claude/CLAUDE.md` (or the `~/.config/claude` equivalents) are real files.
- **Engram memory daemon**: started in the background on agent launches when its health check fails (`ENGRAM_PORT`, default `7437`).
- **Control App plugins**: the bb and Paseo plugins are declared in `home/.chezmoidata/ai/apps.toml`; `mise run sync-app-plugins` reconciles them while their daemons run (a stopped daemon is a warning, and `chezmoi apply` skips the step).

## Local & Cloud Inference

- **`llm <serve|stop|status|logs|pull|bench>`** — the local model on `127.0.0.1:8321`: omlx on Apple Silicon, llama.cpp elsewhere, reading `~/.config/local-llm/config.json`. `pull` fetches the model for this machine's engine with `hf`, `bench` hands off to `llama-bench` or `mlx_lm`.

## Shell

zsh (plain, no framework) with a starship prompt; bash shares the same exports, aliases, prompt and integrations. Plugins (autosuggestions, syntax highlighting, fzf-tab) arrive via `chezmoi apply`; completions come from carapace.

- **Keys**: `Right` accepts the autosuggestion; `Alt+←/→` word motion and `Alt+Backspace` word delete (in tmux too); `Up/Down` prefix history, `Ctrl-R` atuin; `Shift+←/→` directory back/forward, `Shift+↑` parent, `Shift+↓` fzf child jump; `Esc Esc` toggles `sudo`. tmux pane switching moved to **Alt+Shift+Arrows** (plain Alt+Arrows now reach the shell).
- **Abbreviations** (zsh only): edit `~/.config/zsh/abbreviations` and reload; expansion runs on Space/Enter.
- **Add a completion**: carapace covers most CLIs (`carapace --list`). If missing, add a spec YAML to `home/private_dot_config/carapace/exact_specs/` (loaded at runtime, e.g. `chezmoi.yaml`); for CLIs with no dynamic completion engine keep a small `#compdef` wrapper in `home/private_dot_config/exact_zsh/exact_completions/` (like `_doggo`).

## Repository Layout

`home/` is the source root (`.chezmoiroot`); everything else is repo-only.

| Path | Contents |
| --- | --- |
| `home/.chezmoi.yaml.tmpl` | Host config template (detection, prompts, toolchains, `secrets.age`); rendered only by `chezmoi init` |
| `home/.profiles/` | One folder per profile: `profile.toml`, an optional `key.txt.age`, optional encrypted file variants |
| `home/.chezmoidata/` | Flat domain TOML (`ai/`, `brew.toml`, `repositories.toml`, `supply-chain.toml`) and layered package catalogs (`base/packages/`, `os/<distro>/packages.toml`) |
| `home/.chezmoiexternals/` | External archives and repos (`themes`, `ai`, `zsh`) |
| `home/.chezmoitemplates/` | Shared partials under `base/` and `os/<distro>/`, plus the Code/Cursor settings JSON under `editors/` (the extension list lives in the `common/` install script) |
| `home/.chezmoiscripts/` | Ordered scripts: `before/` -> `common/` -> `os/<distro>/` -> `toolchains/` |
| `home/.chezmoiignore.tmpl` | Per-host path gating |
| `home/private_dot_config/` | XDG configs (`shell`, `zsh`, `bash`, `nvim`, `git`, `tmux`, `claude`, `pi`, `dcg`, `nono`, `local-llm`, ...) |
| `home/private_dot_local/exact_bin/` | User CLIs: `agent`, `agent-ssh`, `llm` |
| `.mise.toml`, `.mise/tasks/` | Repo tasks: `setup` and `check` in `.mise.toml`; task files `apply`, `build-containers`, `ci`, `deploy`, `docs-tools`, `host-id`, `lint`, `purge`, `sync-app-plugins`, `test`, `update` |
| `tests/` | Repo-only Bats suites |
| `containers/` | Multi-arch Dockerfiles; `main` builds, tests and publishes them to GHCR and Docker Hub (`ci-docker.yaml`) |

Apply pipeline:

```text
home/.chezmoi.yaml.tmpl              -> ~/.config/chezmoi/chezmoi.yaml (chezmoi init only)
.chezmoiscripts/os/<distro>/.init.sh -> read-source-state pre-hook
.chezmoiscripts/before/              -> age key, OS bootstrap, package install
home/* (files, modify_*, externals)  -> rendered configs, symlinks, externals
.chezmoiscripts/common/              -> mise tools, helm plugins, editor extensions, bat cache, login shell, init cache
.chezmoiscripts/os/<distro>/         -> OS defaults, LaunchAgents, CA bundle
.chezmoiscripts/toolchains/          -> nono packs, omlx links
```

Test suites (`mise run test` runs the fast tier; `mise run test --all` the full regression, dispatched across cells with `mise run ci [cells…]`):

| Suite | Scope |
| --- | --- |
| `tests/render-{core,packages,sandbox}.bats` | Template rendering, non-interactive init, the OS/arch/account render matrix, rendered nono profiles (shared `tests/render-helper.bash`) |
| `tests/render-ai-{routing,harnesses,apps,skills}.bats` | AI-stack renders: role/model/effort routing, harness configs, control apps, the ship skill and skill externals (shared `tests/render-helper.bash`) |
| `tests/packages.bats` | Applied package state, aggregate CLI smoke, Intel MacPorts vs ARM Homebrew routing |
| `tests/ai-{dcg,launcher,sandbox,ssh,agents}.bats` | DCG guards, the `agent` launcher, sandbox grants and live probes, agent-ssh, the shared agent stack (shared `tests/ai-helper.bash`) |
| `tests/pi-usage.bats` | The pi footer and usage extensions |
| `tests/lean-preset.bats` | The pi `/preset` extension: session model/thinking switch, subagent routes, persisted choice |
| `tests/llm.bats` | The `llm` command: engine selection, config, serve/stop/status/logs, pull, bench |
| `tests/ci-annotate.bats` | The CI failure annotator: bats blocks and build logs become check-run annotations |
| `tests/config.bats` | Applied XDG configs, git defaults, shell behavior, `chezmoi data` |

- Common phases (`.mise.toml`, `.mise/tasks/`): `mise setup`, `mise check` (read-only), `mise deploy` (human-only: lint → apply → test), `mise update`, `mise purge` (human-only: deep cache purge, refused under `AGENT_SANDBOX`/CI); primitives: `mise lint`, `mise apply`, `mise test`.
- `mise update` also runs routine cleanup via `topgrade`; removing undeclared packages is manual (`brew bundle cleanup --file=<Brewfile>` lists them; `port unsetrequested <name>`).
- Run targeted tests: `mise run test -- tests/render-ai-routing.bats` or `mise run test -- --filter-tags suite:ai`.

## 🧰 Toolchains & Tools

Inventory of user-facing tools per toolchain, casks, and App Store apps. Generated from `home/.chezmoidata` by `mise run docs-tools`; do not edit by hand. Assumes an interactive, unrestricted desktop host with `personal_apps` on and all toolchains enabled.

<!-- tools:start -->

Install Manager Legend:

- `system`: the native manager — `brew` on Apple Silicon macOS, `macports` on Intel macOS, `apt`/`dnf`/`pacman` on Ubuntu/Fedora/Arch.
- `cask`: Homebrew cask.
- `mise ✅`: installed by mise. Parentheses list platforms whose manager differs from the primary.
- `helm`: Helm plugin; `external`: installed by bootstrap outside a package manager.
- `✅` = installed on all architectures; `❌` = not installed on that OS; `❌ (arch)` = missing on that architecture. Library and service probes are omitted.

### 🛠 Common CLI

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [age-plugin-yubikey](https://github.com/str4d/age-plugin-yubikey) | YubiKey plugin for age encryption | `mise ✅` (macOS Intel: `macports`) | ✅ | ❌ | ❌ | ❌ |
| [ast-grep](https://ast-grep.github.io) | Structural code search and rewrite | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [atuin](https://github.com/atuinsh/atuin) | Shell history sync and search | `mise ✅` (macOS Intel: `macports`; Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [bat](https://github.com/sharkdp/bat) | Syntax-aware pager | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [btop](https://github.com/aristocratos/btop) | Resource monitor | `mise ✅` (macOS: `system`) | ✅ | ✅ | ✅ | ✅ |
| [carapace](https://carapace.sh) | Multi-shell argument completer | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [chezmoi](https://www.chezmoi.io) | Dotfiles manager | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [curl](https://curl.se) | HTTP transfer toolkit | `system` | ✅ | ✅ | ✅ | ✅ |
| [dcg](https://github.com/Dicklesworthstone/destructive_command_guard) | Destructive command guard | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [delta](https://github.com/dandavison/delta) | Git diff pager | `mise ✅` (macOS Intel: `macports`) | ✅ | ✅ | ✅ | ✅ |
| [difftastic](https://github.com/Wilfred/difftastic) | Structural diff tool | `mise ✅` (Fedora: `dnf`; Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [direnv](https://direnv.net) | Directory-aware env loader | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [doggo](https://github.com/mr-karan/doggo) | Modern DNS client | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [dust](https://github.com/bootandy/dust) | Disk usage viewer | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [eza](https://github.com/eza-community/eza) | Modern ls replacement | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [fd](https://github.com/sharkdp/fd) | Fast find alternative | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [fzf](https://github.com/junegunn/fzf) | Fuzzy finder | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Git](https://git-scm.com) | Distributed version control | `system` | ✅ | ✅ | ✅ | ✅ |
| [GitHub CLI](https://cli.github.com) | GitHub command-line client | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [glow](https://github.com/charmbracelet/glow) | Terminal markdown renderer | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [GNU Coreutils](https://www.gnu.org/software/coreutils) | GNU userland tools | `system` | ✅ | ✅ | ✅ | ✅ |
| [GnuPG](https://gnupg.org) | OpenPGP encryption toolkit | `system` | ✅ | ✅ | ✅ | ✅ |
| [hyperfine](https://github.com/sharkdp/hyperfine) | Command benchmarking | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [jnv](https://github.com/ynqa/jnv) | Interactive JSON viewer with jq | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [jq](https://jqlang.org) | JSON processor | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [lazygit](https://github.com/jesseduffield/lazygit) | Terminal UI for Git | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [mas](https://github.com/mas-cli/mas) | Mac App Store CLI | `brew` | ✅ | ❌ | ❌ | ❌ |
| [Meslo LG Nerd Font](https://github.com/ryanoasis/nerd-fonts) | Monospaced Nerd Font for terminals and editors | `system` | ❌ | ❌ | ❌ | ✅ |
| [mise](https://mise.jdx.dev) | Runtime and tool version manager | `external` | ✅ | ✅ | ✅ | ✅ |
| [Neovim](https://neovim.io) | Modal code editor | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [nono](https://github.com/nolabs-ai/nono) | Filesystem, network and process sandbox | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [OpenSSH](https://www.openssh.com) | SSH client and agent | `system` | ✅ | ✅ | ✅ | ✅ |
| [ouch](https://github.com/ouch-org/ouch) | Painless compression | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [pinentry-mac](https://github.com/GPGTools/pinentry) | GnuPG passphrase prompt for macOS | `system` | ✅ | ❌ | ❌ | ❌ |
| [rclone](https://rclone.org) | Cloud storage sync | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [ripgrep](https://github.com/BurntSushi/ripgrep) | Recursive text search | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [sd](https://github.com/chmln/sd) | Intuitive sed alternative | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [starship](https://starship.rs) | Cross-shell prompt | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [step](https://github.com/smallstep/cli) | X.509 certificate toolkit | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [tealdeer](https://github.com/tealdeer-rs/tealdeer) | Fast tldr client | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [tmux](https://github.com/tmux/tmux) | Terminal multiplexer | `system` | ✅ | ✅ | ✅ | ✅ |
| [topgrade](https://github.com/topgrade-rs/topgrade) | System-wide upgrader | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [vivid](https://github.com/sharkdp/vivid) | LS_COLORS theme generator | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [worktrunk](https://worktrunk.dev) | Git worktree manager for humans and agents | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [xh](https://github.com/ducaale/xh) | Friendly HTTP client | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [Yazi](https://github.com/sxyazi/yazi) | Terminal file manager | `mise ✅` (Arch: `pacman`) | ✅ | ✅ | ✅ | ✅ |
| [zoxide](https://github.com/ajeetdsouza/zoxide) | Smarter cd command | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### Agy

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Antigravity CLI](https://antigravity.google) | Google's Antigravity agent CLI | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🤖 AI and Inference

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Engram](https://github.com/Gentleman-Programming/engram) | Agent memory and MCP server | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [exa-mcp-server](https://npmjs.com/package/exa-mcp-server) | Exa search and fetch MCP server | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Hugging Face CLI](https://huggingface.co/docs/huggingface_hub) | Model download and repository CLI | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) | Local GGUF inference server | `mise ✅` (macOS Intel: `brew`) | ❌ (arm64) | ✅ | ✅ | ✅ |
| [oMLX](https://github.com/jundot/omlx) | Local Apple Silicon inference | `system` | ❌ (amd64) | ❌ | ❌ | ❌ |
| [Pyright](https://github.com/microsoft/pyright) | Python type checker and language server (agent LSP) | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [SkyPilot](https://docs.skypilot.co) | Multi-cloud workload launcher | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [typescript-language-server](https://github.com/typescript-language-server/typescript-language-server) | TypeScript and JavaScript language server (agent LSP) | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### Bb

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [bb](https://github.com/get-bb/bb) | Multi-device control plane for coding agents | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🟠 Claude Code

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Claude Code](https://code.claude.com) | Anthropic coding agent CLI | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [claude-powerline](https://github.com/Owloops/claude-powerline) | Statusline for Claude Code | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### ☁️ Cloud

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [AWS CLI](https://github.com/aws/aws-cli) | Manage AWS services | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Azure CLI](https://github.com/Azure/azure-cli) | Manage Azure resources | `system` (macOS ARM: `cask`) | ✅ | ✅ | ✅ | ✅ |

### Codex

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Codex CLI](https://developers.openai.com/codex) | OpenAI's Codex agent CLI | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🐳 Containers

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Colima](https://github.com/abiosoft/colima) | Container runtime VM for macOS | `mise ✅` | ✅ | ❌ | ❌ | ❌ |
| [dive](https://github.com/wagoodman/dive) | Container image layer explorer | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Docker](https://www.docker.com) | Docker CLI (Engine on Linux; Colima on macOS) | `system` | ✅ | ✅ | ✅ | ✅ |
| [Docker Buildx](https://docs.docker.com/build/buildx) | Extended docker build | `system` | ✅ | ✅ | ✅ | ✅ |
| [Docker Compose](https://docs.docker.com/compose) | Multi-container app orchestration | `system` | ✅ | ✅ | ✅ | ✅ |
| [lazydocker](https://github.com/jesseduffield/lazydocker) | Terminal UI for Docker | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Lima](https://lima-vm.io) | Linux virtual machines | `mise ✅` | ✅ | ❌ | ❌ | ❌ |

### ✨ Extras

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [OpenSC](https://github.com/OpenSC/OpenSC) | Smart card middleware | `system` | ✅ | ❌ | ❌ | ❌ |
| [pam-u2f](https://github.com/Yubico/pam-u2f) | U2F PAM module | `system` | ✅ | ❌ | ❌ | ❌ |
| [qrencode](https://fukuchi.org/works/qrencode) | QR code generator | `system` | ✅ | ✅ | ✅ | ✅ |
| [YubiKey Manager](https://github.com/Yubico/yubikey-manager) | YubiKey configuration tool | `system` | ✅ | ❌ | ❌ | ❌ |

### 🐹 Go

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Go](https://go.dev) | Go language toolchain | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [gopls](https://github.com/golang/tools/tree/master/gopls) | Go language server | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🏗️ Infrastructure as Code

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [OpenTofu](https://opentofu.org) | Open source Terraform fork | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [SOPS](https://github.com/getsops/sops) | Secrets encryption | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Terragrunt](https://github.com/gruntwork-io/terragrunt) | Terraform wrapper | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### ☕ Java

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Apache Maven](https://maven.apache.org) | Java build and dependency tool | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [OpenJDK](https://openjdk.org) | Java runtime and compiler | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### ☸️ Kubernetes

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Helm](https://helm.sh) | Kubernetes package manager | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [helm-diff](https://github.com/databus23/helm-diff) | Helm release diffing | `helm` | ✅ | ✅ | ✅ | ✅ |
| [k3d](https://k3d.io) | Lightweight K3s clusters | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [k9s](https://k9scli.io) | Terminal UI for Kubernetes | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [kubecolor](https://github.com/kubecolor/kubecolor) | Colorize kubectl output | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [kubectl](https://kubernetes.io/docs/reference/kubectl) | Kubernetes command-line client | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Kubescape](https://github.com/kubescape/kubescape) | Kubernetes security scanner | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [kubesess](https://github.com/Ramilito/kubesess) | Switch kubecontexts quickly | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [oc](https://github.com/openshift/oc) | OpenShift CLI | `mise ✅` | ✅ | ❌ (arm64) | ❌ (arm64) | ❌ (arm64) |
| [stern](https://github.com/stern/stern) | Tail multi-pod logs | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [yq](https://github.com/mikefarah/yq) | YAML processor | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🟢 Node.js

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Bun](https://bun.com) | Fast JS runtime and bundler | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [Node.js](https://nodejs.org) | JS runtime with npm | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### Paseo

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Paseo CLI](https://paseo.sh) | Multi-agent control plane for coding agents | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🥧 Pi

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent) | Minimal extensible terminal coding agent | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🐍 Python

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Python](https://www.python.org) | Python runtime and pip tooling | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [uv](https://github.com/astral-sh/uv) | Fast Python package manager | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🦀 Rust

| Tool | Description | Install | macOS | Ubuntu | Fedora | Arch |
| --- | --- | --- | --- | --- | --- | --- |
| [Rust](https://www.rust-lang.org) | Rust toolchain | `mise ✅` | ✅ | ✅ | ✅ | ✅ |
| [rust-analyzer](https://github.com/rust-lang/rust-analyzer) | Rust language server (agent LSP) | `mise ✅` | ✅ | ✅ | ✅ | ✅ |

### 🍺 Homebrew Casks

Apple Silicon Mac with `personal_apps`.

| App | Description |
| --- | --- |
| [AnyDesk](https://anydesk.com) | Remote desktop access |
| [Brave Browser](https://brave.com) | Privacy-focused web browser |
| [calibre](https://calibre-ebook.com) | E-book manager |
| [Cryptomator](https://cryptomator.org) | Cloud storage encryption |
| [Cursor](https://www.cursor.com) | AI-powered code editor |
| [draw.io Desktop](https://www.drawio.com) | Diagram editor |
| [Ghostty](https://ghostty.org) | GPU-accelerated terminal |
| [Google Drive](https://www.google.com/drive/download) | Cloud storage desktop client |
| [HandBrake](https://handbrake.fr) | Video transcoder |
| [IINA](https://iina.io) | Modern media player |
| [JetBrains Toolbox](https://www.jetbrains.com/toolbox-app) | Manage JetBrains IDEs |
| [KeePassXC](https://keepassxc.org) | Password manager |
| [Keka](https://www.keka.io) | File archiver |
| [Kindle Previewer](https://kdp.amazon.com/en_US/help/topic/G202131170) | E-book preview tool |
| [LocalSend](https://localsend.org) | Local network file transfer |
| [LuLu](https://objective-see.org/products/lulu.html) | Outbound firewall |
| [Maccy](https://maccy.app) | Clipboard manager |
| [macFUSE](https://github.com/macfuse/macfuse) | Filesystem in userspace support |
| [Meslo LG Nerd Font](https://github.com/ryanoasis/nerd-fonts) | Monospaced Nerd Font for terminals and editors |
| [MonitorControl](https://github.com/MonitorControl/MonitorControl) | External display controls |
| [OnyX](https://www.titanium-software.fr/en/onyx.html) | macOS maintenance utility |
| [Pearcleaner](https://github.com/alienator88/Pearcleaner) | Remove app leftovers |
| [Rectangle](https://rectangleapp.com) | Window manager |
| [RustDesk](https://rustdesk.com) | Open-source remote desktop |
| [Signal](https://signal.org) | Private messenger |
| [Spotify](https://www.spotify.com) | Music streaming client |
| [Stats](https://github.com/exelban/stats) | Menu bar system monitor |
| [Syncthing](https://syncthing.net) | Peer-to-peer file sync |
| [Telegram Desktop](https://desktop.telegram.org) | Telegram client |
| [Thaw 2](https://github.com/thaw-app/Thaw) | Menu bar manager |
| [tinyMediaManager](https://www.tinymediamanager.org) | Media file organizer |
| [Tor Browser](https://www.torproject.org) | Privacy browser |
| [Transmission](https://transmissionbt.com) | BitTorrent client |
| [VeraCrypt](https://www.veracrypt.fr) | Disk encryption |
| [Visual Studio Code](https://code.visualstudio.com) | Code editor |
| [XnView MP](https://www.xnview.com/en/xnviewmp) | Image viewer and organizer |
| [Yandex Disk](https://disk.yandex.com) | Cloud storage desktop client |
| [Zoom](https://zoom.us/download) | Video conferencing |

### 🍎 App Store (mas)

Apple Silicon Mac with `personal_apps`.

| App | Description |
| --- | --- |
| [Amphetamine](https://apps.apple.com/app/amphetamine/id937984704) | Keep-awake utility |
| [Brother iPrint&Scan](https://apps.apple.com/app/brother-iprint-scan/id1193539993) | Printer and scanner utility |
| [CotEditor](https://apps.apple.com/app/coteditor/id1024640650) | Plain text editor |
| [Keynote](https://www.apple.com/keynote) | Apple presentations |
| [Numbers](https://www.apple.com/numbers) | Apple spreadsheets |
| [Pages](https://www.apple.com/pages) | Apple word processor |
| [Slack](https://slack.com) | Team messaging |
| [Tailscale](https://tailscale.com) | Mesh VPN client |
| [WhatsApp](https://www.whatsapp.com/download) | Messenger client |
| [Windows App](https://www.microsoft.com/windows-app) | Microsoft remote desktop client |
| [WireGuard](https://www.wireguard.com) | VPN client |
| [Xcode](https://developer.apple.com/xcode) | Apple IDE |

<!-- tools:end -->
