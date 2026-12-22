# The ship-app adapter contract

`scripts/ship-app` is the skill's only door to a control app: it picks the app
and calls one adapter, `scripts/apps/<app>.sh`, with the same verb. A new
control app — T3 Code, Orca, ... — is one adapter script implementing this
contract; nothing else in the skill folder changes.

For `spawn`, the dispatcher owns the options: it parses them, checks the
prompt file, and normalizes `--base` to a ref, then hands the result to the
adapter as the environment — `SHIP_PROMPT_FILE`, `SHIP_ROLE`, `SHIP_HARNESS`,
`SHIP_MODEL`, `SHIP_EFFORT`, `SHIP_BASE_REF` (already a `refs/*` ref or a
pass-through object id, never a bare branch), `SHIP_BRANCH`, `SHIP_TITLE` and
`SHIP_SCHEMA_FILE` — and calls the adapter's `spawn` with no options. No
adapter parses spawn options or normalizes a base ref. Every other verb keeps
its options on the command line, forwarded untouched.

## Rules every adapter follows

- POSIX `sh`, plain shell, not a template. `set -eu`.
- Result on stdout only; diagnostics on stderr; non-zero exit on any failure.
  A caller captures stdout as data — one stray word of prose breaks it.
- Source `config.env` (the skill's one rendered file) and let real env vars win:
  `: "${VAR:=default}"` in `config.env` gives that for free. Built-in defaults
  in the adapter come last, so the adapter runs from the unapplied source tree
  too.
- `jq` is available wherever a verb needs to read an app's JSON.
- A harness named `agy` takes its model and effort through: ticket 03's live
  check verified `agy` 1.6.1 `--model` / `--effort`, so no adapter strips them
  any more. Only the provider mapping stays app-specific — Paseo's built-in
  provider for agy is `antigravity`, bb's is `acp-antigravity`.
- Only `spawn`, `delete` and `archive` get dispatcher logic; every other
  verb is forwarded to the adapter untouched.

## Verbs

| Verb | Contract |
| --- | --- |
| `detect` | exit 0 when this session runs inside the app or its daemon answers. On failure print, on stderr, the command that starts the daemon — the app's own documented command, never a guessed verb. |
| `spawn --role R --ticket T --spec S [--harness H --model M --effort E --base B --schema-file F --context-file C] [--repair n]` | parse and normalize the options once, build the prompt, start the thread through the adapter's env handoff, print the thread id as the only stdout line. A writer gets a new worktree; `checker` and `reviewer` get no worktree and no branch: the thread runs in the caller's workspace and reads the diffs against the ref named, its base being `--base` or — when no base is given — the ticket's branch, the repair's `<feature>/<NN>-r<n>` with `--repair n`. |
| `spawn --role reviewer --spec S --base B [--context-file C ...]` | a reviewer without a ticket: the prompt is the brief, the optional notes and the spec line, titled `reviewer: <feature>`, where `<feature>` is the spec's directory. `--base` is required; `--branch` is refused. |
| `spawn --role worker --spec S --branch N --context-file C [--base B ...]` | a post-gate repair worker without a ticket: the prompt is the brief, the notes and the spec line, titled `worker: <N>`, on branch `N`. `--branch` and `--context-file` are required. |
| `spawn --role R --prompt-file F [--title T --branch N --harness H --model M --effort E --base B --schema-file S]` | the escape hatch: the prompt file, title and branch are given, nothing is assembled. |
| `model <id>` | print the model the thread actually runs — a route read back, never the one that was asked for. Non-zero when the thread reports none. |
| `wait <id> --timeout S` | exit 0 when the thread is idle; non-zero on error or timeout. `S` is seconds. |
| `output <id>` | print the thread's final text. |
| `stop <id>` | cancel a running thread. |
| `delete <id> [--worktree P] [--branch N] [--base B]` | remove the thread permanently, no prompt, then its worktree `P` with a plain `git worktree remove`. When `P` does not exist, the worktree that has `N` checked out stands in for it; when none does, or `N` is not given, the thread, the branch and everything else are kept and the verb fails with "no worktree at `P` to check" — a caller with no worktree to check omits `--worktree`. Before the adapter is called, the worktree is refused with a non-zero exit when it carries uncommitted changes, is locked — read from git's record, so a locked entry whose directory is gone is refused too — or `git status` or `git worktree list` fails: the thread, the worktree and the branch are all kept. A worktree `git worktree remove` then refuses is kept with its branch and the verb fails naming it. Branch `N` is removed only when merged into `B`, and that judgment requires `B` — no checkout's HEAD stands in for it. A branch `git worktree list --porcelain` shows checked out elsewhere is kept; otherwise `git update-ref -d` deletes the ref against the commit judged, so a branch moved since is kept. Without `B` the branch is kept, and so is any unmerged one. It never runs `git worktree prune`. |
| `archive <id> [--worktree P] [--branch N] [--base B]` | soft-delete: archive the thread through the adapter — the transcript stays, the active sidebar clears — then remove its worktree `P` and the branch merged into `B` under exactly the rules `delete` follows: the same refusals, the same kept leftovers, the same merged-into-`B` judgment. |
| `ask-parent --message-file F` | send the message in `F` to this thread's parent, for a thread that needs a decision. Fail non-zero naming the reason when no parent can be found. |

`ship-app spawn` assembles the prompt itself, in this order: the shared Role
Brief body, the ticket file's text, optionally an `## Orchestrator notes`
section carrying the `--context-file` content, then a line `Spec: <path>`
naming the spec as given. The brief is `<role>.md` under `SHIP_ROLES_DIR`, defaulting to
`~/.config/agents/roles`; a missing brief or ticket is a refusal, never a
thread with an invented role. The thread is titled `<role> <NN>: <ticket
title>`, where `NN` is the leading number of the ticket file's name and the
title is its H1 with that `NN:` prefix stripped; the branch is
`<feature>/<NN>`, or `<feature>/<NN>-r<n>` with `--repair n`, where `<feature>`
is the ticket's grandparent directory — the feature directory that carries
`issues/`. The read-only roles `checker` and `reviewer` derive no branch and no
worktree: their thread runs in the caller's workspace at `--base` — the
gated commit for a reviewer — or at the ticket's branch (the repair's branch
with `--repair n`) when no base is given, and no branch-switch instruction
rides the prompt. A spawn without `--ticket`
leaves the ticket out of the prompt; only a reviewer with `--base` and a worker
with `--branch` and `--context-file` may omit it. `ship-app` removes a prompt
file it assembled once the adapter returns.

App selection in `ship-app`, in order: `SHIP_APP` when set; else the adapter
whose env marker this session carries (`PASEO_AGENT_ID` → paseo,
`BB_PROJECT_ID` or `BB_CLI` → bb); else probe every adapter's `detect` —
exactly one answering wins, two answering with no marker fails naming both
(`SHIP_APP` breaks the tie), none answering fails printing each adapter's
start command.

Optional env: `SHIP_RUN_ID` labels every thread an adapter starts, so a run's
threads are found for cleanup; apps without labels document the gap.
`SHIP_ROLES_DIR` points `spawn` at another directory of `<role>.md` briefs.
`PASEO_PARENT_ID` is how the paseo adapter finds the parent `ask-parent`
messages.

## The two adapters today, and their quirks

### paseo

- `detect`: `paseo status`; start command `paseo daemon start`.
- `spawn`: `paseo run --no-wait -q` with `--title`, `--provider` for the
  harness — `agy` mapping to Paseo's built-in `antigravity` provider —
  `--model`/`--thinking` for model and effort, `--env SHIP_APP=paseo`,
  `--label role=<role>` and `--label ship-run=$SHIP_RUN_ID`, and
  `--new-workspace worktree --worktree-mode branch-off --new-branch <N>` with
  `--base` set to the normalized ref the dispatcher hands over (a bare branch
  arrives as `refs/heads/<B>`; a `refs/*` base or a hex object id — the gated
  sha — passes through unchanged). Inside a Paseo session the orchestrator's own agent
  id is forwarded as `--env PASEO_PARENT_ID=$PASEO_AGENT_ID`, so the thread's
  `ask-parent` reaches its parent. Paseo has no detached worktree mode: a
  spawn with a base and no branch — a read-only role — takes no worktree and
  no branch, `--cwd '$PWD'` runs it in the caller's workspace, and no
  throwaway branch is ever made. `-q` prints the id alone. Every option is
  passed only when given: no harness means no `--provider`, no branch means no
  branch-off flags, no base means paseo's own default.
- Paseo 0.21.1 rejects `--output-schema` combined with `--no-wait`, and the
  spawn always runs `--no-wait`: with `--schema-file` the adapter folds the
  schema and "reply with exactly this JSON" into the prompt file's content and
  spawns from the combined file, the way bb does.
- `model`: `paseo inspect --json`, then the `Model` field of the `paseo
  inspect` table — 0.21.1's `--json` may omit `.model` while the table prints
  it — falling back to the last 40 log lines.
- `wait`/`stop`/`delete`/`archive` map to `paseo wait/stop/delete/archive`;
  `output` takes the last assistant message's text out of `paseo logs --json
  --tail 200`, because raw log lines break the callers that parse one JSON
  object (`ship-verdict`) and bloat orchestrator context.
- `ask-parent`: `paseo send "$PASEO_PARENT_ID" --prompt-file <file>`; a
  thread whose environment carries no `PASEO_PARENT_ID` has no parent, and
  the verb fails naming that.

### bb

- `detect`: `bb status`; the start command is whatever `bb --help` names, so
  the adapter says that instead of guessing a verb.
- `spawn`: `bb thread spawn --json --new-environment worktree --parent-self
  --parent-notifications auto --permission-mode full` with `--title`,
  `--prompt-file`, `--provider` for the harness, `--model`,
  `--reasoning-level` for effort, `--base-branch` with the normalized base ref
  the dispatcher hands over and
  `--permission-mode full`, which is what keeps an unattended worker from
  stopping on approvals. The id is `.id` of the JSON. An unset `BB_PROJECT_ID`
  fails the spawn early — bb refuses it without a project — telling the
  operator to run from a bb thread or set the variable. `--parent-self` and
  `--parent-notifications auto`, what make `ask-parent` reach a parent at all,
  ride only when `BB_THREAD_ID` is set: outside a bb thread there is no parent
  to reach.
- bb refuses `--base-branch` alongside `--environment-provider`, so the
  worktree comes from `--new-environment worktree` — which names the branch
  itself. The named branch therefore reaches the thread as a prompt
  instruction: the adapter appends "run `git switch -c <N>` before any edit"
  to the prompt file's content.
- bb has no native output schema: with `--schema-file` the adapter appends the
  schema and "reply with exactly this JSON" to the prompt file's content and
  spawns from the combined file.
- A read-only role (`checker`, `reviewer`) takes no `--new-environment
  worktree` and no `--base-branch`: it runs in the caller's workspace through
  `--environment '$PWD'` and reads the diffs with `git diff` / `git show`.
- bb has no thread labels: `SHIP_RUN_ID` cannot ride on the thread there, so
  cleanup keeps its own record of the ids `spawn` printed.
- `model`: `.executionOptions.model` of `bb thread show --json`; `output`:
  `.output` of `bb thread output --json`; `delete` passes `--yes` because bb
  confirms otherwise; `archive` maps to `bb thread archive`.
- `ask-parent`: the parent is `.thread.parentThreadId` of `bb status --json`;
  no parent id means the verb fails naming that, then the message goes as
  `bb thread tell <parent> --message-file <file>`.
