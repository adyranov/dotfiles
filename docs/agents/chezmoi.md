# Chezmoi layout and data

Read this before editing anything under `home/`; AI paths also need [ai-stack.md](ai-stack.md). `.chezmoiroot` is `home`, so files outside it are never applied. Consult <https://www.chezmoi.io/> and treat undocumented behavior as unsupported.

| To change | Edit |
| --- | --- |
| A data domain (AI, brew, repositories, supply chain) | flat TOML under `home/.chezmoidata/` — zero template directives; templates read `.ai.*`, `.brew.*`, `.repositories.*` |
| A toolchain's package set | `home/.chezmoidata/base/packages/<toolchain>.toml` |
| One distro's system packages or Linux APT/DNF repos | `home/.chezmoidata/os/<distro>/packages.toml`, `home/.chezmoidata/repositories.toml` |
| An external archive or repo (themes, AI, zsh plugins) | `home/.chezmoiexternals/<name>.toml.tmpl`; never a per-directory `.chezmoiexternal` |
| Host registration, profile settings, distros, or age config | `home/.profiles/<name>/` (`profile.toml`, optional `key.txt.age`, optional `*.age` variants), `home/.chezmoidata/hosts.toml`, `home/.chezmoidata/distros.toml`, `home/.chezmoi.yaml.tmpl`, `base/helpers/host-id`; user re-runs `chezmoi init` |
| A shared partial | `home/.chezmoitemplates/base/` (`packages/`, `ai/`, `github/`, `headers/`, `helpers/`); VS Code/Cursor settings live in `home/.chezmoitemplates/editors/` and extensions in `run_onchange_after_36_install-editor-extensions.sh.tmpl` |
| Distro bootstrap/install scripts or Brewfile | `home/.chezmoiscripts/os/<distro>/` (bootstrap, install, OS defaults) and `home/.chezmoitemplates/os/darwin/brewfile` |
| A zsh abbreviation | `home/private_dot_config/exact_zsh/private_abbreviations` — plain `key=value`, loaded by `exact_conf.d/60-abbr.zsh` |
| A tmux setting | `home/private_dot_config/exact_tmux/tmux.conf` — one plain config, no plugin manager |
| A setting in an app's managed config | the file under `home/private_dot_config/` — only keys that differ from upstream defaults; a kept key that is not obvious carries a one-line reason |
| SkyPilot | `home/private_dot_config/exact_skypilot/config.yaml` — the task recipes are gone; launch tasks from your own YAML |
| The terminal and editor font | the `font-meslo-lg-nerd-font` cask in `home/.chezmoidata/brew.toml` and `ttf-meslo-nerd` in `home/.chezmoidata/os/archlinux/packages.toml` — desktop hosts only |
| A macOS default | `home/.chezmoiscripts/os/darwin/run_onchange_after_10_configure-darwin.tmpl` |
| Apply order or a one-shot install step | `home/.chezmoiscripts/{before,common,os/<distro>,toolchains}/` — the numeric prefix is the order |
| Which paths apply on a host | `home/.chezmoiignore.tmpl` |
| A legacy path that moves to an XDG home | `home/.chezmoidata/xdg_migrations.toml` — one row per top-level `home/symlink_dot_*` entry, plus `xdg_preserve` rows and `symlink_exceptions` covering every nested `symlink_*` entry |
| A target's name, mode, or rendering | source attributes on the file (`dot_`, `private_`, `exact_`, `executable_`, `modify_`, `symlink_`, `.tmpl`) |
| A package's manager, pin, or selector | the package entry in `home/.chezmoidata/base/packages/*.toml` |
| The release cooldown | `home/.chezmoidata/supply-chain.toml`; one value feeds mise, npm, and pi |
| A supported OS | `darwin`, `ubuntu`, `fedora`, `archlinux` — `home/.chezmoidata/distros.toml`, `home/.chezmoidata/os/<distro>/`, `home/.chezmoiscripts/os/<distro>/` |

- Package catalogs merge in layers — `base/packages/*.toml`, then `os/<family>`, then each `host.distro.layers` entry — through `base/packages/walk` + `select`; a later layer replaces only the fields it sets, and an `include`/`exclude` it sets replaces the earlier selector whole.
- mise is the default manager for user-space CLIs; `manager` is emitted as declared (`brew`, `macports`, `system`, …), so a platform that cannot install through mise declares its own manager in the layer that owns it — Intel macOS takes those ports from `os/macports/packages.toml`.
- Packages track upstream latest: `pin` is the rare exception, carries a why-comment, and is bumped with a probe pass in the user's terminal.
- `chezmoi apply` converges config and installs missing packages; upgrades run separately via `mise run update` (`topgrade`, `mise upgrade`, `brew upgrade`, `nono pull`). Arch runs `pacman -Syu` during apply because it has no partial upgrades.
- **Legacy→XDG state moves**: `home/.chezmoidata/xdg_migrations.toml` is the single list of moves, gated by the same toolchains as the `.chezmoiignore.tmpl` block that governs each link. Every top-level `home/symlink_dot_*` entry needs a row, because chezmoi replaces a real directory with that link without warning and the migrate suite fails without it. A nested `symlink_*` target that can hold real content gets an `[[xdg_preserve]]` row — the script moves such a real entry to `<path>.pre-chezmoi` after the legacy moves — and every other nested link is listed in `[[symlink_exceptions]]` with a one-line reason; the drift test fails on any `symlink_*` entry missing from all three. `run_onchange_before_10_migrate-app-state.sh.tmpl` refuses the apply rather than merging two live trees; its content carries a state marker naming what sits at every path it would move or preserve, so it re-runs when a legacy path reappears as a real tree instead of on every apply. A running app may hold the moved directory open, so stop it if the move misbehaves; this is a note, not a guard, and nothing in the apply checks it.
- **Profiles**: resolution order is `[hosts.<key>]` (`label` + `profile` only, keyed by 16-hex `sha256("dotfiles-host:" + machine_id)` via `mise run host-id`) → `PROFILE` → the profile the current config already names → init prompt → `minimal`. The current-profile step exists so a re-init does not downgrade a configured machine; a machine with no prior profile still gets `minimal`. `minimal` (fast CI) and `full` (full regression) are keyless public profiles; private profiles carry `key.txt.age`.
- **One home per setting**: machine entry picks a profile; detection supplies machine facts (OS, arch, `distros.toml`, Intel `macports`, container/WSL); the profile owns everything else (`ai_accounts`, `personal_apps`, `toolchains` — omitted = `[defaults]`, `[]` = core only — `restricted`, `corporate_ca`, optional `[identity]` and `[env]`).
- **Profile privacy & keys**: profile names and plain settings reveal no employer or private host. Owner git identity sits in `[identity]`; employer-specific files live as `*.age` variants (`ssh.conf.age`, `buildkitd.toml.age`, `maven-settings.xml.age`) rendered via `home/.chezmoitemplates/profile/file` (empty render removes the target). Age is enabled iff `key.txt.age` exists; switching profiles with the same key hash skips re-decryption, and switching to a keyless profile deletes the decrypted identity and lets `exact_` prune prior decrypted targets (including `~/.local/share/mkcert`).
- **Diff pager**: `diff.pager` is `delta`, so `chezmoi diff` needs it on `PATH`; the package data excludes darwin/amd64 (no release asset) and the macports layer covers that host, so an Intel Mac registered with neither manager has no delta and its `chezmoi diff` fails rather than degrading. `add.secrets: "error"` makes an unencrypted secret fail the add; `chezmoi add --secrets=warning|ignore` is the per-run override.
- **Toolchains**: `core` is always on; `pi`/`claude` → `ai` → `node` + `python`; `kubernetes` → `docker`.
- **Pruning**: targets are removed only because their parent directory is `exact_`; there is no repo-wide prune list.

## Rules that protect security

- Secrets reach the repo only age-encrypted (`.secrets.age`, `encrypted_*.age`) or not at all.
- A path that must never reach a host is excluded in `home/.chezmoiignore.tmpl`.
- Any env value naming an employer, private host, or person goes in an encrypted profile variant, never plain `[env]` (which renders verbatim to `~/.config/shell/exports.d/profile.sh`).
- Never edit a rendered `$HOME` file to make a check pass; edit the source and let the user apply.
- Externally supplied data — externals, upstream packs, `chezmoi data` — is untrusted input for templates.
