# Tests and validation

Bats suites live in `tests/` and never deploy to `$HOME`.

## Policy

Test only behavior something else depends on (rendered tool configs, guard/sandbox denials, package routing, profile/key handling). A refactor adds no tests and passes existing ones unchanged. One case per behavior, with a failure message naming what broke; removing a feature removes its tests.

| To change or cover | Edit |
| --- | --- |
| Template rendering, init, profiles/keys, AI cross-refs, OS/arch/distro render matrix | `tests/render-{core,packages,sandbox}.bats`, `tests/render-ai-{routing,harnesses,apps,skills}.bats` |
| Applied packages, CLI smoke, Intel MacPorts vs ARM Homebrew routing | `tests/packages.bats` |
| DCG guards, `agent` launcher, nono profiles, harness parity, live sandbox probes | `tests/ai-{dcg,launcher,sandbox,ssh,agents}.bats` |
| DCG pack and git rules (precision-first: each anchored row has a block case and a false-positive case) | `tests/dcg-{packs,git}.bats` |
| Pi footer and `/usage` extensions | `tests/pi-usage.bats` |
| Pi `/preset` extension | `tests/lean-preset.bats` |
| `llm` CLI (engine, config, serve/stop/status/logs, pull, bench) | `tests/llm.bats` |
| Applied XDG config, git defaults, shell behavior, `chezmoi data` | `tests/config.bats` |
| CI failure annotator (`.github/scripts/annotate-suite-failures.sh`) | `tests/ci-annotate.bats` |
| Shared setup and assertions | `tests/helper.bash` |

## Commands & Tiers

- `mise run test` — fast tier (`!slow`, 45 s cap).
- `mise run test --all` — full suite (120 s cap).
- Scoped runs (`mise run test -- tests/render-ai-routing.bats`, `--filter '<regex>'`, `--filter-tags <tag>`) drop `!slow` and use the 120 s cap.
- Tag `slow` on anything that exceeds the fast budget (per-file subprocesses, applied packages, network, live sandboxes). `CHECK_DOTFILES_SUITE_TIMEOUT` overrides the cap (CI uses 240 s fast, 420 s host, 600 s WSL); an overrun is a suite bug.

## Shell startup benchmark

`mise run bench-shell` measures interactive zsh startup with `hyperfine` (`zsh -i -c exit`, so `.zshrc` and completion init are covered, 3 warmups and 20 runs) and prints the wall-clock median in milliseconds. It needs `hyperfine`, `jq`, and `zsh` on PATH, runs outside the test suites, and is meant to run in the user's normal terminal rather than an agent sandbox.

Treat a median above ~50 ms as the threshold that justifies adding `zcompile` to the shell setup; below it, the compile step does not pay for itself.

## Rules

- **Invariants only**: prefer concise invariants or one aggregate smoke over exhaustive checks; keep standalone cases for corner cases (manager routing, rejected Brewfile entries, render failures, parity).
- **No source-text tests**: assert rendered output and behavior, never source formatting or line order (narrow `.chezmoidata` hygiene checks are allowed).
- Non-core cases must skip, not fail, under `PROFILE=minimal` (`toolchain_enabled`).

## Ready for review & CI

Changes touching install/OS scripts, package tables, sandbox/launcher, shell startup, or profiles/keys require full CI regression (local `mise run test --all` covers only one host):

1. Run `mise run ci` (all cells).
2. Re-run only failed cells on the fixing commit (`mise run ci docker-archlinux`).
3. Finish with one green `mise run ci` across all cells on that commit.

CI (`.github/workflows/ci.yaml`) runs `mise run lint` + fast tier (`PROFILE=minimal`) on PRs, plus a PR-only step that runs `render-sandbox`, `render-ai-apps`, `claude-sandbox`, `sandbox`, `dcg-packs` and `dcg-git` whole, `slow` cases included (a few seconds), so template, nono profile and DCG regressions fail before merge. Full regression (`mise run test --all`) runs across host, container, and WSL cells on `push` to `main`, weekly, and dispatch. Only the host cell installs `PROFILE=full`; the container and WSL cells install `PROFILE=minimal`. Failed steps emit check-run annotations via `.github/scripts/annotate-suite-failures.sh` over `$RUNNER_TEMP/suite.log`.

Validate locally in the user's terminal: `chezmoi doctor`, `chezmoi diff` / `chezmoi apply --dry-run`, `chezmoi verify`; source-only render: `chezmoi --source . execute-template -f <source>`.
