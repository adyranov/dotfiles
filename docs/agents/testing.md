# Tests and validation

Bats suites live in `tests/` and never deploy to `$HOME`. Write a case in the suite that owns the behavior, and keep it concise.

| To change or cover | Edit |
| --- | --- |
| Template rendering, non-interactive init, AI cross-refs, the OS/arch/host-field render matrix | `tests/render.bats` |
| Applied package state, aggregate CLI smoke, Intel MacPorts vs ARM Homebrew routing | `tests/packages.bats` |
| DCG guards, the `agent` launcher, rendered nono profiles, harness parity, live sandbox probes | `tests/ai.bats` |
| A pi extension's behavior (footer, usage report) | `tests/pi-usage.bats` |
| The pi `/preset` extension's behavior (session switch, subagent routes, persisted choice) | `tests/lean-preset.bats` |
| The `llm` command (engine selection, config, serve/stop/status/logs, pull, bench) | `tests/llm.bats` |
| Applied XDG config, git defaults, shell behavior, `chezmoi data` | `tests/config.bats` |
| CI log-to-annotation script (`.github/scripts/annotate-suite-failures.sh`) | `tests/ci-annotate.bats` |
| Shared setup and assertions | `tests/helper.bash` |
| Where a change needs a test | a behavior change gets a case in the owning suite; documentation-only changes need none |

- Commands: `mise run test` runs every suite; `mise run test -- tests/render.bats` one suite; `--filter-tags suite:ai` a tag; `--filter 'git config'` a name regex; `--count` the discovered total.
- Timeouts are mandatory: `mise run test` caps a run at 120s with a 10s kill-after (`CHECK_DOTFILES_SUITE_TIMEOUT` overrides; CI uses 240 in the fast PR job, 420 in the full matrix, 600 in WSL). A suite that overruns is a suite bug — keep aggregate probes bounded.
- Invariants only: a few high-value invariants or one aggregate smoke beat exhaustive assertions; keep standalone cases for corner cases (manager routing, rejected Brewfile entries, render failures, parity invariants).
- No source-text tests: assert on rendered output and behavior, never on another source file's text or line order. Narrow data-hygiene invariants over source data (no template directives in `.chezmoidata`) are allowed.
- CI (`.github/workflows/ci.yaml`) runs one Linux job on pull requests: `mise run lint`, then a core-only `./install.sh --data=false` and `mise run test`; the full host (all toolchains), container and WSL matrix runs weekly and on dispatch. A case that needs a non-core toolchain must skip, not fail, under that core-only install (`toolchain_enabled`).
- CI failures are published as check-run annotations (`if: failure()` steps run `.github/scripts/annotate-suite-failures.sh` over the step's `$RUNNER_TEMP/suite.log`), so an agent can read what failed from the check-runs API without the raw job log.
- Validate in the user's terminal: `chezmoi doctor`, targeted `chezmoi diff` / `chezmoi apply --dry-run`, `chezmoi verify`; source-only rendering: `chezmoi --source . execute-template -f <source>`.
