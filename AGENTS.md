# Repository Guidelines

## General

- **CRITICAL**: Update `README.md` only for user-facing behavior, setup, or documented command changes; keep it concise with clear overview and essential commands/paths, not internal details, tuning rationale, or exhaustive examples.
- `AGENTS.md` is the only instruction file; do not add `CLAUDE.md`, `GEMINI.md`, or `.github/copilot-instructions.md` aliases. Harnesses read `AGENTS.md` natively (Claude Code >= 2.1.277, Copilot, Cursor, pi, Antigravity), and Copilot loads alias files alongside it, duplicating every instruction.
- All paths here are relative to the repository root. Do NOT prefix commands with `cd` or directory changes.
- See `README.md` > Repository Layout for the directory map. Scripts run in `.chezmoiscripts/before/` -> `common/` -> `os/<distro>/` -> `toolchains/`; the numeric prefix is the order.

## Read before editing

Topic rules live in `docs/agents/`. Read the matching file before touching these paths; the rules there are as binding as this file.

| Touching | Read |
|---|---|
| anything under `home/` (data, templates, scripts, attributes, packages) | `docs/agents/chezmoi.md` |
| AI agents, nono, DCG, skills, roles, MCPs, `executable_agent` | `docs/agents/ai-stack.md` |
| `tests/*.bats` tests, or validating a change | `docs/agents/testing.md` |

## Editing and applying

- **CRITICAL**: Agents must edit chezmoi source files only. Do not edit rendered files under `$HOME` to make tests pass.
- **User-applied changes**: Agents edit chezmoi source and report the destinations to review. The user applies home changes in their own terminal, including positional and global `chezmoi apply`, `mise run apply`, security destinations, agent runtime configs, shell files, and `run_onchange` scripts.
- **Required change workflow**: change source files and write or update concise tests when behavior changes. Review agent edits to this repo with `git diff` before running `chezmoi diff` or `mise run lint` (both render templates on the host), then apply relevant destinations in your terminal and run `mise run test ...` on the applied state; `tests/render.bats` renders from source and can run before applying, while the other suites check the applied state. Documentation-only changes do not require new tests; do not claim test coverage from source-only changes that were not applied.
- **nono drops a grant for a path that does not exist when the profile loads**: create the target before you grant it, or the grant is silently void.
- **A guard must block when it cannot run**: a check that cannot evaluate its input fails closed, never open.
- **A command string DCG would deny belongs in a file**: write it to a script and run that, never smuggle it through a shell command.

## Commands

Use **mise tasks** (`mise run ...`). Feature specs and tickets follow the issue-tracker doc `setup-matt-pocock-skills` seeds (`docs/agents/issue-tracker.md`); this repository is the exception to the usual committed `docs/specs/<feature>/`: they stay local and uncommitted under `.scratch/<feature>/` (`spec.md` and `issues/`).

Gate: mise run check

- `mise run apply --dry-run` — preview a global apply (not a substitute for targeted review).
- `mise run apply` — global apply; requires explicit user approval.
- `mise run lint` — run `prek` hooks.
- `mise run test` — fast Bats tier (`!slow`, 30 s cap).
- `mise run test --all` — full suite (120 s cap); see `docs/agents/testing.md` for filters and tags.
- `mise run ci [cells…]` — dispatch full regression (all cells or named subset: `host-<runner>`, `docker-<distro>`, `wsl`).
- `mise run update` — upgrade packages, `mise` tools, and `nono` packs (decoupled from `chezmoi apply`).
- `chezmoi doctor`, `chezmoi apply --dry-run`

## Coding Style

- Follow `.editorconfig` and `.gitattributes`. `prek` enforces `toml-sort`, `check-toml`, `yamlfmt`, `yamllint`, `markdownlint-cli2`, `editorconfig-checker`, `typos`.
- **Shell**: POSIX `#!/usr/bin/env sh` with `set -eu` (or `#!/usr/bin/env bash` with `set -euo pipefail` when Bash is needed). `UPPER_SNAKE_CASE` constants, `lower_snake_case` locals, `lowerCamelCase` functions; prefer standard utilities (`awk`, `sed`, `grep`, `curl`).
- **Comments**: state only a reason the code cannot show; editing comments must not change rendered output.
  - Keep: non-obvious invariants (e.g. `**/*.age` in `home/.chezmoiignore.tmpl`), `run_onchange` triggers (`# Hash:`, `# TargetMissing:`), and tool directives (`# pragma`, `# shellcheck`).
  - Delete: restatements, history/intent logs, and cross-references to tests or other files.
- **CI**: `.github/workflows/ci.yaml` is the single entry point. PRs run `mise run lint` + fast tier (`PROFILE=minimal`) on one Linux runner; `push` to `main`, weekly schedule, and `workflow_dispatch` run full regression (`mise run test --all`) across host, container, and WSL cells (`push` to `main` also publishes container images). Each cell keeps its name in its job and failure annotation.
- **Secrets**: store `age`-encrypted (`.secrets.age`, `*.age`) or exclude in `.chezmoiignore`.

## Commits

- Use Conventional Commits. Squash incidental fix-ups before review.
- Scopes optional but encouraged: `fix(zsh): ...`, `chore(pre-commit): ...`.
- Allowed types: `build`, `chore`, `ci`, `docs`, `feat`, `fix`, `perf`, `refactor`, `revert`, `style`, `test`.
