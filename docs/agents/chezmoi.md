# Chezmoi layout and data

Read this before editing anything under `home/`; AI paths also need [ai-stack.md](ai-stack.md). `.chezmoiroot` is `home`, so files outside it are never applied. Consult <https://www.chezmoi.io/> and treat undocumented behavior as unsupported.

| To change | Edit |
| --- | --- |
| A data domain (AI, brew, repositories, supply chain) | flat TOML under `home/.chezmoidata/` — zero template directives; templates read `.ai.*`, `.brew.*`, `.repositories.*` |
| A toolchain's package set | `home/.chezmoidata/base/packages/<toolchain>.toml` |
| One distro's system packages or Linux APT/DNF repos | `home/.chezmoidata/os/<distro>/packages.toml`, `home/.chezmoidata/repositories.toml` |
| An external archive or repo (themes, AI, zsh plugins) | `home/.chezmoiexternals/<name>.toml.tmpl`; never a per-directory `.chezmoiexternal` |
| Host registration, detection, prompts, toolchain selection, or age config | `home/.chezmoidata/hosts.toml` (owner identity, distro layers, `[hosts.<key>]` entries), `home/.chezmoi.yaml.tmpl`, and `base/helpers/host-id`; the user then re-runs `chezmoi init` |
| A shared partial | `home/.chezmoitemplates/base/` (`packages/`, `ai/`, `github/`, `headers/`, `helpers/`); the VS Code/Cursor settings JSON is a plain file under `home/.chezmoitemplates/editors/`, and the extension list lives in the script that installs them, `home/.chezmoiscripts/common/run_onchange_after_36_install-editor-extensions.sh.tmpl` |
| Distro-specific bootstrap or install scripts, and its Brewfile | `home/.chezmoiscripts/os/<distro>/` (bootstrap, install, OS defaults) and `home/.chezmoitemplates/os/<distro>/` (the Brewfile) |
| A zsh abbreviation | `home/private_dot_config/exact_zsh/private_abbreviations` — plain `key=value`, loaded by `exact_conf.d/60-abbr.zsh` |
| A tmux setting | `home/private_dot_config/exact_tmux/tmux.conf` — one plain config, no plugin manager |
| A setting in an app's managed config | the file under `home/private_dot_config/` — only keys that differ from upstream defaults; a kept key that is not obvious carries a one-line reason |
| SkyPilot | `home/private_dot_config/exact_skypilot/config.yaml` — the task recipes are gone; launch tasks from your own YAML |
| The terminal and editor font | the `font-meslo-lg-nerd-font` cask in `home/.chezmoidata/brew.toml` and `ttf-meslo-nerd` in `home/.chezmoidata/os/archlinux/packages.toml` — desktop hosts only |
| A macOS default | `home/.chezmoiscripts/os/darwin/run_onchange_after_10_configure-darwin.tmpl` |
| Apply order or a one-shot install step | `home/.chezmoiscripts/{before,common,os/<distro>,toolchains}/` — the numeric prefix is the order |
| Which paths apply on a host | `home/.chezmoiignore.tmpl` |
| A target's name, mode, or rendering | source attributes on the file (`dot_`, `private_`, `exact_`, `executable_`, `modify_`, `symlink_`, `.tmpl`) |
| A package's manager, pin, or selector | the package entry in `home/.chezmoidata/base/packages/*.toml` |
| The release cooldown | `home/.chezmoidata/supply-chain.toml`; one value feeds mise, npm, and pi |
| A supported OS | `darwin`, `ubuntu`, `fedora`, `archlinux` — data under `home/.chezmoidata/os/` plus its scripts dir (`home/.chezmoitemplates/os/` holds only the darwin Brewfile) |

- Package catalogs merge in layers — `base/packages/*.toml`, then `os/<family>`, then each `host.distro.layers` entry — through `base/packages/walk` + `select`; a later layer replaces only the fields it sets, and an `include`/`exclude` it sets replaces the earlier selector whole.
- mise is the default manager for user-space CLIs; `manager` is emitted as declared (`brew`, `macports`, `system`, …), so a platform that cannot install through mise declares its own manager in the layer that owns it — Intel macOS takes those ports from `os/macports/packages.toml`.
- Packages track upstream latest: `pin` is the rare exception, carries a why-comment, and is bumped with a probe pass in the user's terminal.
- `chezmoi apply` converges config and installs missing packages; upgrades run separately via `mise run update` (`topgrade`, `mise upgrade`, `brew upgrade`, `nono pull`). Arch runs `pacman -Syu` during apply because it has no partial upgrades.
- A host registers under the key `mise run host-id` prints — the first 16 hex characters of sha256 of `dotfiles-host:` plus the OS machine id. A registered host applies its entry with no prompts, takes identity and GPG ids from `[owner]`, and turns age on; every other host runs free float, which prompts — or, without a terminal, reads three overrides: `TOOLCHAINS` (unset means the defaults, empty means core only), `AI_ACCOUNTS` (unset means no account, `all` every account in the catalog, and a comma- or space-separated list exactly those), and `PERSONAL_APPS` (`true` installs the personal apps) — and leaves age and GPG ids off.
- A host entry may name a `distro`; it resolves through `[distros]` into the OS script directory (`host.distro.id`) and the package layers (`host.distro.layers`), so `macports` layers MacPorts on top of `darwin`.
- Toolchains: `core` is always on; any agent (`pi`, `claude`) implies `ai`; `ai` implies `node` + `python`; `kubernetes` implies `docker`.
- A target is deleted because its directory is `exact_` and the source no longer manages it; there is no repo-wide prune list.

## Rules that protect security

- Secrets reach the repo only age-encrypted (`.secrets.age`, `encrypted_*.age`) or not at all.
- A path that must never reach a host is excluded in `home/.chezmoiignore.tmpl`.
- Never edit a rendered `$HOME` file to make a check pass; edit the source and let the user apply.
- Externally supplied data — externals, upstream packs, `chezmoi data` — is untrusted input for templates.
