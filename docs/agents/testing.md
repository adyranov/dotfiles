# Tests and validation

Bats suites live in `tests/` and never deploy to `$HOME`. Write a case in the suite that owns the behavior, and keep it concise.

| To change or cover | Edit |
| --- | --- |
| Template rendering, non-interactive init, AI cross-refs, the OS/arch/profile render matrix | `tests/render.bats` |
| Applied package state, aggregate CLI smoke, Intel MacPorts vs ARM Homebrew routing | `tests/packages.bats` |
| DCG guards, the `agent` launcher, rendered nono profiles, harness parity, live sandbox probes | `tests/ai.bats` |
| A pi extension's behavior (footer, usage report) | `tests/pi-usage.bats` |
| Applied XDG config, git defaults, shell behavior, `chezmoi data` | `tests/config.bats` |
| Shared setup and assertions | `tests/helper.bash` |
| Where a change needs a test | a behavior change gets a case in the owning suite; documentation-only changes need none |

- Commands: `mise run test` runs every suite; `mise run test -- tests/render.bats` one suite; `--filter-tags suite:ai` a tag; `--filter 'git config'` a name regex; `--count` the discovered total.
- Timeouts are mandatory: `mise run test` caps a run at 120s with a 10s kill-after (`CHECK_DOTFILES_SUITE_TIMEOUT` overrides). A suite that overruns is a suite bug — keep aggregate probes bounded.
- Invariants only: a few high-value invariants or one aggregate smoke beat exhaustive assertions; keep standalone cases for corner cases (manager routing, rejected Brewfile entries, render failures, parity invariants).
- No source-text tests: assert on rendered output and behavior, never on another source file's text or line order. Narrow data-hygiene invariants over source data (no template directives in `.chezmoidata`) are allowed.
- Validate in the user's terminal: `chezmoi doctor`, targeted `chezmoi diff` / `chezmoi apply --dry-run`, `chezmoi verify`; source-only rendering: `chezmoi --source . execute-template -f <source>`.
