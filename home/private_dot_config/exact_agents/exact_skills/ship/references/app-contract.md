# The ship-app adapter contract

`scripts/ship-app` is the skill's only door to a control app: it picks the app
and execs one adapter, `scripts/apps/<app>.sh`, with the same verb and options.
A new control app — T3 Code, Orca, ... — is one adapter script implementing
this contract; nothing else in the skill folder changes.

## Rules every adapter follows

- POSIX `sh`, plain shell, not a template. `set -eu`.
- Result on stdout only; diagnostics on stderr; non-zero exit on any failure.
  A caller captures stdout as data — one stray word of prose breaks it.
- Source `config.env` (the skill's one rendered file) and let real env vars win:
  `: "${VAR:=default}"` in `config.env` gives that for free. Built-in defaults
  in the adapter come last, so the adapter runs from the unapplied source tree
  too.
- `jq` is available wherever a verb needs to read an app's JSON.
- A harness named `agy` takes no model and no effort — agy threads run agy's
  default model with the role brief in the prompt. The adapter drops `--model`
  and `--effort` itself, so a caller's mistake cannot smuggle them in.

## Verbs

| Verb | Contract |
| --- | --- |
| `detect` | exit 0 when this session runs inside the app or its daemon answers. On failure print, on stderr, the command that starts the daemon — the app's own documented command, never a guessed verb. |
| `spawn --role R --harness H --model M --effort E --base B --branch N --title T --prompt-file F [--schema-file S]` | start the thread in a new worktree off `B` on branch `N`; print the thread id as the only stdout line. `B` resolves against the local repo (`refs/heads/<name>`), not the remote: the orchestrator merges locally. |
| `model <id>` | print the model the thread actually runs — a route read back, never the one that was asked for. Non-zero when the thread reports none. |
| `wait <id> --timeout S` | exit 0 when the thread is idle; non-zero on error or timeout. `S` is seconds. |
| `output <id>` | print the thread's final text. |
| `stop <id>` | cancel a running thread. |
| `delete <id>` | remove the thread permanently, no prompt. |

App selection in `ship-app`, in order: `SHIP_APP` when set; else the adapter
whose env marker this session carries (`PASEO_AGENT_ID` → paseo,
`BB_PROJECT_ID` or `BB_CLI` → bb); else probe every adapter's `detect` —
exactly one answering wins, two answering with no marker fails naming both
(`SHIP_APP` breaks the tie), none answering fails printing each adapter's
start command.

Optional env: `SHIP_RUN_ID` labels every thread an adapter starts, so a run's
threads are found for cleanup; apps without labels document the gap.

## The two adapters today, and their quirks

### paseo

- `detect`: `paseo status`; start command `paseo daemon start`.
- `spawn`: `paseo run --no-wait -q` with `--provider` for the harness,
  `--model`/`--thinking` for model and effort, a native `--output-schema`
  taking the schema file path, `--env SHIP_APP=paseo`,
  `--label role=<role>` and `--label ship-run=$SHIP_RUN_ID`, and
  `--new-workspace worktree --worktree-mode branch-off --base
  refs/heads/<B> --new-branch <N>`. `-q` prints the id alone.
- `model`: `paseo inspect --json`, falling back to the last 40 log lines —
  inspect has carried no model field on every release seen so far.
- `wait`/`stop`/`delete` map to `paseo wait/stop/delete`; `output` is the last
  200 log lines, paseo having no single final-output verb.

### bb

- `detect`: `bb status`; the start command is whatever `bb --help` names, so
  the adapter says that instead of guessing a verb.
- `spawn`: `bb thread spawn --json` with `--provider`, `--model`,
  `--reasoning-level` for effort, `--title`, `--prompt-file`, and a
  `git-worktree` environment whose inputs name the new branch, based on
  `refs/heads/<B>`. The id is `.id` of the JSON.
- bb has no native output schema: with `--schema-file` the adapter appends the
  schema and "reply with exactly this JSON" to the prompt file's content and
  spawns from the combined file.
- bb has no thread labels: `SHIP_RUN_ID` cannot ride on the thread there, so
  cleanup keeps its own record of the ids `spawn` printed.
- `model`: `.executionOptions.model` of `bb thread show --json`; `output`:
  `.output` of `bb thread output --json`; `delete` passes `--yes` because bb
  confirms otherwise.
