#!/usr/bin/env bats
# bats file_tags=suite:render

load 'helper'
load 'render-helper'

# Skill renders: the ship skill's prompt, config and adapters, the skill externals, and the library and role hygiene.

# bats test_tags=slow
# The skill itself names no ports any more: the one rendered file carries them,
# and each adapter owns its daemon-start refusal and its schema route.
# bats test_tags=slow
@test "the ship skill's rendered config names both app ports and each adapter refuses with its start command" {
  local ship="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship" file="$BATS_TEST_TMPDIR/ship-config.env" paseo bb
  render_with_data "$ship/config.env.tmpl" "$file"
  paseo="$(chezmoi_data -r '.ai.apps.paseo.port')"
  bb="$(chezmoi_data -r '.ai.apps.bb.port')"
  [ "$paseo" != null ] && [ "$bb" != null ] || fail "ai/apps.toml names no app ports"
  grep -Fq "SHIP_PASEO_PORT:=$paseo" "$file" || fail "the rendered config.env does not name Paseo's port $paseo: $(cat "$file")"
  grep -Fq "SHIP_BB_PORT:=$bb" "$file" || fail "the rendered config.env does not name bb's port $bb: $(cat "$file")"

  # Each no-daemon refusal prints a start command: Paseo's is confirmed against its
  # CLI, bb's is whatever `bb --help` names rather than a guessed verb.
  grep -Fq 'paseo daemon start' "$ship/exact_scripts/apps/executable_paseo.sh" \
    || fail "the paseo adapter does not print Paseo's start command"
  grep -Fq 'bb --help' "$ship/exact_scripts/apps/executable_bb.sh" \
    || fail "the bb adapter does not point at the verb bb --help names"

  # Both Paseo (0.21.1 rejects --output-schema with --no-wait) and bb fold the
  # schema into the prompt.
  grep -Fq 'Reply with exactly this JSON' "$ship/exact_scripts/apps/executable_paseo.sh" \
    || fail "the paseo adapter does not fold the schema into the prompt"
  grep -Fq 'Reply with exactly this JSON' "$ship/exact_scripts/apps/executable_bb.sh" \
    || fail "the bb adapter does not fold the schema into the prompt"
}

@test "the ship prompt carries the ship-app route flags, the verdict schema, the gate, the repair branch and the draft PR" {
  local file="$BATS_TEST_TMPDIR/ship-route.md" tmpl="$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" limit
  # A pi-only host whose derived baseline is `fast`: every row is a pi mapping, so
  # each names the model id and the thinking level the spawn passes.
  render_with_data "$tmpl" "$file" \
    '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true,"claude":false,"agy":false}}'

  # A pi row splits into the flags it becomes: provider-qualified model id,
  # thinking level. The spawn passes both, so a row is never optional.
  [ "$(ship_row "$file" orchestrator 3)" = github-copilot/gpt-6.2-sol ] \
    || fail "the orchestrator row is not the pi mapping's model id: $(grep '^| `orchestrator`' "$file")"
  [ "$(ship_row "$file" orchestrator 4)" = high ] \
    || fail "the orchestrator row is not the pi mapping's thinking level: $(grep '^| `orchestrator`' "$file")"
  [ "$(ship_row "$file" reviewer 3)" = github-copilot/claude-sonnet-5.5 ] \
    || fail "the reviewer row is not the pi mapping's model id: $(grep '^| `reviewer`' "$file")"
  [ "$(ship_row "$file" reviewer 4)" = high ] \
    || fail "the reviewer row is not the pi mapping's thinking level: $(grep '^| `reviewer`' "$file")"

  # The start is one assembled dispatcher call carrying the row's route, with
  # the ticket's branch <feature>/<NN> riding the --ticket it is passed.
  grep -qF -- 'ship-app spawn --role <role> --ticket <file> --spec <file>' "$file" \
    || fail "the spawn is not the assembled form: $(grep -n 'ship-app spawn' "$file")"
  grep -qF -- '--harness <harness> --model <model> --effort <effort>' "$file" \
    || fail "the spawn does not carry the route flags: $(grep -n 'ship-app spawn' "$file")"
  grep -qF "on the ticket's branch — \`<feature>/<NN>\`" "$file" \
    || fail "the spawn does not name the ticket's branch"

  # The verdicts arrive in the schema rather than in prose, and the verdict
  # script is their only reader: a second malformed reply is a block.
  grep -qF -- '--schema-file' "$file" || fail "no thread gets an output schema"
  grep -qF 'scripts/ship-verdict' "$file" || fail "the verdict does not ride the verdict script"
  grep -qF 'a second malformed reply is a block' "$file" \
    || fail "a malformed verdict is not treated as a block"

  # The orchestrator gates through the gate script on the gated sha, repairs on
  # a branch of its own and PRs.
  grep -qF 'scripts/ship-gate <gated sha> --gate' "$file" \
    || fail "the orchestrator does not gate through the gate script"
  grep -qF 'git worktree remove <path>' "$file" || fail "the verdict worktrees are not removed"
  # The forced removal is gone: what will not come off cleanly is reported, never forced.
  ! grep -qF 'git worktree remove --force <gate worktree>' "$file" \
    || fail "the gate worktree removal is forced again: $(grep -n 'remove --force' "$file")"
  grep -qF '<feature>/<NN>-r1' "$file" || fail 'a repair does not branch <feature>/<NN>-r1'
  grep -qF 'git merge --abort' "$file" || fail "a merge conflict leaves the tree dirty"
  grep -qF 'gh pr create --draft --base <base> --head <branch>' "$file" \
    || fail "the PR step is not the exact draft command"
  grep -qF 'never pushes, rewrites history' "$file" \
    || fail "the worker prompt disagrees with the worker brief on pushing and history"

  # The worker proves its change with the narrowest check; the repo's Gate:
  # is not the worker's: the verdict is the orchestrator's gate on the
  # merged tree, and the old per-worker gate requirement is gone.
  grep -qF 'narrowest check that exercises it' "$file" \
    || fail "the worker does not run its narrowest check: $(grep -n 'gate' "$file")"
  grep -qF 'the one you run once on the merged tree' "$file" \
    || fail "the merged-tree gate is not kept as the verdict"
  ! grep -qF 'declared gate in its worktree' "$file" \
    || fail "the per-worker gate requirement survived: $(grep -n 'declared gate' "$file")"
  ! grep -qF 'because a worktree cannot run the full gate' "$file" \
    || fail "the old worktree-cannot-gate rule survived: $(grep -n 'cannot run the full gate' "$file")"
  grep -qF 'gh auth status' "$file" || fail "preflight does not check gh auth"

  # The waits, the read-backs and the cleanup ride the dispatcher, never an app CLI.
  grep -qF 'ship-app wait <id> --timeout <seconds>' "$file" || fail "the wait takes no remaining budget"
  grep -qF 'ship-app delete <id>' "$file" || fail "a run's threads are never deleted"
  ! grep -qE 'paseo (run|wait|logs|stop|delete|ls|inspect|daemon|status)' "$file" \
    || fail "the skill still runs a paseo command: $(grep -n 'paseo ' "$file")"
  ! grep -qF 'bb thread' "$file" || fail "the skill still runs a bb command: $(grep -n 'bb thread' "$file")"
  ! grep -qF 'bb --help' "$file" || fail "the skill still fills a table from bb --help: $(grep -n 'bb --help' "$file")"

  # The git steps stay in the forms the sandbox guard allows: nothing bypasses the
  # hooks and nothing discards work.
  ! grep -qF 'core.hooksPath' "$file" || fail "a git step bypasses the hooks: $(grep -n 'core.hooksPath' "$file")"
  ! grep -qF 'branch -D' "$file" || fail "a git step discards a branch: $(grep -n 'branch -D' "$file")"
  ! grep -qF 'worktree prune' "$file" || fail "a git step prunes worktrees behind the report: $(grep -n 'worktree prune' "$file")"

  # A local tracker is uncommitted, so its text travels in the prompt: the ticket
  # and its criteria to the worker and the checker, the spec to the reviewer.
  grep -qF 'the prompt is the source' "$file" || fail "a local tracker's text has no stated source"
  grep -qF 'paste the ticket' "$file" || fail "a local tracker's ticket is not pasted in"
  grep -qF "the spec's text into the reviewer's" "$file" || fail "the spec is not pasted for the reviewer"

  # The per-run override names a harness: the row then supplies the model and the
  # effort from that harness's own table, and an alias has nothing to resolve it.
  grep -qF 'reviewer=claude' "$file" || fail "the harness-shaped override is not named"
  grep -qF 'reviewer=opus' "$file" || fail "an alias override is not the refused example"
  grep -qF 'A name is a harness and never a model' "$file" || fail "the override rule is not stated"

  # Every wave is capped at ai.subagent_limit, the number pi-subagents caps at.
  limit="$(python3 -c 'import sys,tomllib; print(tomllib.load(open(sys.argv[1],"rb"))["ai"]["subagent_limit"])' "$REPO_ROOT/home/.chezmoidata/ai/roles.toml")"
  grep -qF "start at most $limit worker threads together" "$file" \
    || fail "the wave is not capped at ai.subagent_limit ($limit): $(grep -n 'worker threads' "$file")"
  grep -qF 'ai.subagent_limit' "$file" || fail "the wave cap does not name its source"

  # The pipeline is per ticket first: the checker judges a ticket's own diff
  # against its own criteria before that ticket merges, the gate runs once over
  # the merged tree, and the reviewer once on the gated commit.
  for section in 'The checker, per ticket, before that ticket merges' \
    'The gate, once, after every ticket is merged' \
    'The reviewer, once, after the gate passes'; do
    grep -qF "### $section" "$file" || fail "the pipeline does not state '$section'"
  done
  ! grep -qF 'the checker on the gated commit' "$file" \
    || fail "the old checker-after-the-gate order survived: $(grep -n 'gated commit' "$file")"

  # Two guards: the conductor reports the model a thread actually ran, and
  # re-runs a ticket's own test before accepting that ticket's pass.
  grep -qF 'read back which model it actually ran' "$file" \
    || fail "a started thread's model is not read back"
  grep -qF 'ship-app model <id>' "$file" || fail "the model read-back has no verb"
  grep -qF 'Silent model substitution' "$file" || fail "the model read-back does not say why"
  grep -qF "re-run that ticket's own test command" "$file" \
    || fail "a worker's pass is accepted without re-running its test"
  grep -qF '22.5% false `VERIFIED` claims' "$file" \
    || fail "the evidence re-check does not say why"
}

@test "the ship preflight reads the tracker's root and delegates the ticket parsing to the script" {
  local file="$BATS_TEST_TMPDIR/ship-preflight.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" '{"toolchains":{"agy":true}}'
  # The feature root comes from the tracker doc, not from an assumption: the
  # fallback is one directory holding the spec and the issues.
  grep -qF 'docs/agents/issue-tracker.md' "$file" \
    || fail "the feature root is not read from the tracker doc"
  grep -qF 'docs/specs/<feature>/' "$file" || fail "the fallback root is not named"
  grep -qF '<root>/spec.md' "$file" || fail "the spec is not <root>/spec.md"
  grep -qF '<root>/issues/*.md' "$file" || fail "the tickets are not <root>/issues/*.md"
  ! grep -qF '.scratch/' "$file" || fail "the retired scratch root survived: $(grep -n '.scratch' "$file")"

  # The parsed fields are the ones a ticket written there carries: the criteria
  # are the checkbox items, and a ticket whose dependencies are unmet waits —
  # the orchestrator never invents an order.
  ! grep -qF 'depends-on' "$file" || fail "the preflight still reads YAML frontmatter keys"
  grep -qF '`- [ ]`' "$file" || fail "criteria are not the checkbox items"
  grep -qF 'you do not invent an order' "$file" \
    || fail "the orchestrator may invent a ticket order"

  # The ticket parsing is the preflight script's, not the orchestrator's: the
  # skill names the script as the entry point, and a Blocked by token that is
  # neither a number nor a resolvable title is refused, never read as none.
  grep -qF "Validation is the script's, not yours" "$file" \
    || fail "the ticket parsing is not delegated to the preflight script"
  grep -qF 'scripts/ship-preflight <root> --base <branch>' "$file" \
    || fail "the preflight script is not the named entry point"
  grep -qF 'a missing line, an unknown token or a cycle is refused, never read as none' "$file" \
    || fail "an unresolved Blocked by token is not refused"

  # The Tools line is a field like the others: mise tool specs, checked before
  # any thread starts, and a missing spec is one operator install line, never
  # a worker install.
  grep -qF '`Tools:` spec through `mise where`' "$file" \
    || fail "the tool specs are not checked with mise where"
  grep -qF 'one operator `mise install` line' "$file" \
    || fail "missing tool specs do not print one operator install line"
  grep -qF "a declared tool reaches a worktree only through the operator's preflight \`mise install\` line" "$file" \
    || fail "the tool refusal does not say the operator installs"
  grep -qF 'never runs `mise install`, `mise use` or `mise trust`' "$file" \
    || fail "the worker brief does not forbid installing or trusting tools"
  grep -qF 'never edits mise config or state' "$file" \
    || fail "the worker brief does not forbid editing mise config or state"
}

@test "the ship skill archives merged workers, watches CI directly and keeps no ledger" {
  local file="$BATS_TEST_TMPDIR/ship-v3.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" '{"toolchains":{"agy":true}}'

  # The threads still carry the run id, as the label the adapters ride.
  grep -qF 'SHIP_RUN_ID=<run-id>' "$file" \
    || fail "the threads do not carry the run id"

  # The merge retires the worker's git side and archives its thread while
  # the transcript stays; a failed ticket keeps both, unarchived.
  grep -qF 'ship-app archive <worker-id> --worktree <path> --branch <feature>/<NN> --base <integration branch>' "$file" \
    || fail "a merged worker is not archived with its worktree and branch"
  grep -qF 'stays unarchived with its worktree intact' "$file" \
    || fail "a failed or blocked ticket is archived anyway"

  # The read-only threads are archived too, bare: they own no worktree or
  # branch, so every thread of the run leaves the sidebar cleanly.
  grep -qF 'scripts/ship-app archive <checker-id>' "$file" \
    || fail "the checker's thread is not archived after its verdict"
  grep -qF 'scripts/ship-app archive <reviewer-id>' "$file" \
    || fail "the reviewer's thread is not archived after its verdict"

  # After the CI wait, merged post-gate repair workers and superseded ticket
  # attempts are archived too; archive safely keeps unmerged branches and
  # dirty worktrees.
  grep -qF 'scripts/ship-app archive <id> --worktree <path> --branch <name> --base <integration branch>' "$file" \
    || fail "post-gate repairs and superseded attempts are not archived after the wait"

  # The read-only threads run in the Lane workspace: no throwaway branch.
  grep -qF "this Lane's workspace" "$file" \
    || fail "the read-only threads do not run in the Lane workspace"
  ! grep -qF 'ship-ro' "$file" || fail "a throwaway branch survived: $(grep -n 'ship-ro' "$file")"

  # The checker inspects the ticket's own diff for test removals and skip
  # markers itself; no separate guard script and no flag exist any more.
  grep -qF 'inspects the diff itself for test cases deleted without replacement' "$file" \
    || fail "the checker does not inspect the diff for test changes"
  grep -qF 'authorizes the test removal' "$file" \
    || fail "an authorized test removal is not the exception"

  # The CI wait is direct gh against the draft PR: watch with --fail-fast,
  # read the failing run's bounded log, and an empty check list is never a
  # pass. The failure feeds the bounded repair: one repair, then one
  # escalated attempt.
  grep -qF 'gh pr checks <pr> --watch --fail-fast' "$file" \
    || fail "the CI wait is not the direct gh watch"
  grep -qF 'gh run view <id> --log-failed | tail -n 80' "$file" \
    || fail "the failing run's log is not read directly"
  grep -qF 'An empty check list is not a pass' "$file" \
    || fail "an empty check list can read as a pass"
  grep -qF -- '--repair 2' "$file" || fail "a red cell has no escalated repair"

  # The review-r2 cuts: no Run Ledger, no reaper, no CI watcher, no tamper
  # guard, and no vestige of any of them.
  ! grep -qF 'scripts/ship-state' "$file" || fail "the Run Ledger survived: $(grep -n 'ship-state' "$file")"
  ! grep -qF 'scripts/ship-reap' "$file" || fail "the reaper survived: $(grep -n 'ship-reap' "$file")"
  ! grep -qF 'scripts/ship-ci' "$file" || fail "the CI watcher survived: $(grep -n 'ship-ci' "$file")"
  ! grep -qF 'scripts/ship-tamper' "$file" || fail "the tamper guard survived: $(grep -n 'ship-tamper' "$file")"
  ! grep -qF 'Run Ledger' "$file" || fail "the Run Ledger is still named: $(grep -n 'Run Ledger' "$file")"
}

@test "the scratch ignore drops a feature's spec, tickets and noise, and leaves docs/specs committable" {
  # Asserted against .gitignore itself: container images ship without .git, so git
  # check-ignore cannot answer there even when the rules are correct.
  grep -qxF '.scratch/' "$REPO_ROOT/.gitignore" || fail ".scratch is not ignored"
  ! grep -qE '^docs/specs/?$' "$REPO_ROOT/.gitignore" \
    || fail "docs/specs is ignored, where a normal repo commits it"
}

@test "the ship skill gates on the base branch's gate line and pushes the gated sha" {
  local file="$BATS_TEST_TMPDIR/ship-gate.md"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_agents/exact_skills/ship/SKILL.md.tmpl" "$file" '{"toolchains":{"agy":true}}'
  grep -qF 'git show <base>:AGENTS.md' "$file" \
    || fail "the gate line is not read from the base branch: $(grep -n 'Gate' "$file")"
  grep -qF '<gated sha>:refs/heads/<branch>' "$file" \
    || fail "the finish is not a by-hash push of the gated commit: $(grep -n 'push' "$file")"
  ! grep -qF 'push -u origin' "$file" \
    || fail "the old by-branch push survived"
}

# bats test_tags=slow
@test "skill externals render one exact archive target per skill in libraries.toml" {
  local out="$BATS_TEST_TMPDIR/ai-externals.toml"
  render_with_data "$REPO_ROOT/home/.chezmoiexternals/ai.toml.tmpl" "$out" '{"toolchains":{"ai":true}}'

  python3 - "$out" "$REPO_ROOT" <<'PY'
import pathlib, sys, tomllib

data = tomllib.loads(open(sys.argv[1], "rb").read().decode("utf-8"))
libs = tomllib.loads((pathlib.Path(sys.argv[2]) / "home/.chezmoidata/ai/libraries.toml").read_text())["ai"]["libraries"]
repos = libs["repositories"]
skills = {name: lib for lib in libs["skills"].values() for name in lib["include"]}
targets = {key for key in data if key.startswith(".config/agents/skills/")}
assert targets == {f".config/agents/skills/{name}" for name in skills}, f"unexpected skill targets: {sorted(targets)}"
for name, lib in skills.items():
    entry = data[f".config/agents/skills/{name}"]
    repo = repos[lib["repository"]]
    # An upstream that nests skills under a category dir strips one more component.
    path = lib.get("path")
    assert entry["type"] == "archive", f"{name}: {entry}"
    assert entry["url"] == f"https://github.com/{repo['repo']}/archive/{repo['ref']}.tar.gz", f"{name}: {entry}"
    assert entry["stripComponents"] == (4 if path else 3), f"{name}: {entry}"
    assert entry["include"] == [f"*/skills/{path}/{name}/**" if path else f"*/skills/{name}/**"], f"{name}: {entry}"
    assert entry["exact"] is True, f"{name}: {entry}"
# A group that loses its path would render flat and still pass the loop above.
assert data[".config/agents/skills/to-spec"]["include"] == ["*/skills/engineering/to-spec/**"]
assert data[".config/agents/skills/karpathy-guidelines"]["stripComponents"] == 3
assert data[".config/agents/skills/karpathy-guidelines"]["include"] == ["*/skills/karpathy-guidelines/**"]
assert ".config/llama.cpp/qwen-froggeric.jinja" in data
PY
}

@test "no library include list or role skill list names a ce- skill" {
  python3 - "$REPO_ROOT" <<'PY' || fail "a ce- skill reference survived"
import pathlib, sys, tomllib

ai = pathlib.Path(sys.argv[1]) / "home/.chezmoidata/ai"
libs = tomllib.loads((ai / "libraries.toml").read_text())["ai"]["libraries"]
roles = tomllib.loads((ai / "roles.toml").read_text())["ai"]["roles"]
bad = [f"libraries.skills.{g}.include: {s}" for g, lib in libs["skills"].items() for s in lib.get("include", []) if s.startswith("ce-")]
bad += [f"roles.{r}.skills: {s}" for r, rd in roles.items() for s in rd.get("skills", []) if s.startswith("ce-")]
if bad:
    sys.exit("\n".join(bad))
PY
}
