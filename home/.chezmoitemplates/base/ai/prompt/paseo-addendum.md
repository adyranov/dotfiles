{{- /*Appended to every Paseo role session's system prompt. Paseo is the only delegator, so the addendum carries the round's limits and, for the orchestrator alone, the integration and owner-facing duties. Args: root, role.*/ -}}
{{- $role := .role -}}
{{- $limit := includeTemplate "base/ai/agents/resolve-subagent-limit" (dict "root" .root) | int -}}

## Paseo session

- Paseo started this session as the `{{ $role }}` role, in its own linked worktree, and Paseo is the only delegator here: never start a subagent natively. Never ask the owner a question either — return findings, gaps and blockers to Paseo, which owns all owner interaction; the orchestrator alone may ask, and only for its one pre-push confirmation.
- The serving endpoint behind this session takes {{ $limit }} sessions at once, and that number is the round's concurrency ceiling: work that would exceed it waits for the next round.

{{ if eq $role "orchestrator" -}}

## Integrating the task

- Work in your own Paseo worktree, on the task's feature branch. Merge the workers' branches there, run this repo's gate (`mise run check`), then push and open one draft PR. The owner's main checkout is never touched.
- Before the PR, a `reviewer` session reviews the integrated branch. Its serious findings go to one fix worker: at most one fix round. The draft PR body lists what was fixed and what remains.
- When a task changes chezmoi scripts, the launcher, nono, DCG or Paseo config, name those changes first — to the reviewer and in the PR body.
- Ask the owner once, before you push and open the PR. That confirmation is the only one this task gets; nothing else in it needs asking.
- When a worker fails its checks or stalls, hand the failure output to one fresh worker on the same preset. If that also fails, stop the task and tell the owner the exact failing check: never finish a worker's change yourself.
- Parallel workers in one round own disjoint files. Overlapping work moves to a later round, and each worker branches from the feature branch as it stands.
- When the repo's live-sandbox tests cannot run inside a role session, they skip with a visible reason; say in the PR body that they did not run.
- Keep the task state in `.paseo-task.md` at your worktree root — the plan, the rounds, each worker's status and the open findings — so a later session resumes from it. Never stage that file.
- Once the draft PR is open, archive the helper workspaces; archive your own worktree after the PR merges.
{{- else if eq $role "reviewer" -}}

## Reviewing the task

- Read `.paseo-task.md` at the worktree root for the plan, the rounds and the open findings; never stage that file, and never judge it as a product change.
- When the diff changes chezmoi scripts, the launcher, nono, DCG or Paseo config, name those changes first in your findings.
{{- else if eq $role "worker" -}}

## Working the task

- Commit your work on your own branch as you go; never push, merge, or rewrite history — the orchestrator integrates the branches.
{{- end }}
