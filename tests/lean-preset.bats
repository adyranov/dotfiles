#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The extension reads presets.json from pi's agent root by walking up from its own
# module path, so a scratch agent dir is enough: no pi runtime and no network.
@test "pi /preset switches the session, stamps subagent routes, persists its choice and warns only on a missing file" {
  require_cmd node
  local src="$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/extensions/lean-preset/index.ts"
  local agent="$BATS_TEST_TMPDIR/agent" bare="$BATS_TEST_TMPDIR/bare" empty="$BATS_TEST_TMPDIR/empty" broken="$BATS_TEST_TMPDIR/broken"
  assert_file_exists "$src"
  mkdir -p "$agent/extensions/lean-preset" "$bare/extensions/lean-preset" "$empty/extensions/lean-preset" "$broken/extensions/lean-preset"
  cp "$src" "$agent/extensions/lean-preset/index.ts"
  cp "$src" "$bare/extensions/lean-preset/index.ts"
  cp "$src" "$empty/extensions/lean-preset/index.ts"
  cp "$src" "$broken/extensions/lean-preset/index.ts"
  # A host that lists no account with a preset renders an empty route table, which is
  # not the same thing as a presets.json that is missing.
  printf '{}\n' >"$empty/presets.json"
  printf '{"free": ' >"$broken/presets.json"
  cat >"$agent/presets.json" <<'EOF'
{
  "free": {
    "orchestrator": "provB/big-model:low",
    "explorer": "provA/small-model:low",
    "researcher": "provA/small-model:low",
    "worker": "provA/worker-model:medium",
    "reviewer": "provA/reviewer-model:xhigh"
  },
  "deepseek": {
    "orchestrator": "provA/big-model:high",
    "explorer": "provB/small-model:off",
    "researcher": "provB/small-model:off",
    "worker": "provB/worker-model:high",
    "reviewer": "provB/reviewer-model:max"
  },
  "balanced": {
    "orchestrator": "provA/big-model:high",
    "explorer": "provB/small-model:off",
    "researcher": "provB/small-model:off",
    "worker": "provB/worker-model:xhigh",
    "reviewer": "provB/reviewer-model:max"
  }
}
EOF

  run node --input-type=module -e '
    const { default: leanPreset } = await import("'"$agent"'/extensions/lean-preset/index.ts");
    const bad = (why) => { console.error(why); process.exit(1); };
    const stub = (impl) => {
      const events = new Map();
      const commands = {};
      const api = {
        changes: [],
        entries: [],
        on: (name, fn) => events.set(name, fn),
        registerCommand: (name, opts) => { commands[name] = opts; },
        setModel: async (model) => { api.changes.push(`model:${model.provider}/${model.id}`); return true; },
        setThinkingLevel: (level) => { api.changes.push(`thinking:${level}`); },
        appendEntry: (type, data) => { api.entries.push({ type, data }); },
        getThinkingLevel: () => "low",
      };
      impl(api);
      return { api, commands, events };
    };
    const notices = [];
    let chosen = null;
    const ctx = (history, model = { provider: "provB", id: "big-model" }) => ({
      model,
      thinkingLevel: "low",
      modelRegistry: { find: (provider, id) => ({ provider, id }) },
      sessionManager: { getEntries: () => history },
      ui: { notify: (msg) => notices.push(msg), setFooter: (factory) => { chosen = factory; } },
    });

    const { api, commands, events } = stub(leanPreset);
    if (!commands.preset) bad("no /preset command registered");
    await events.get("session_start")({}, ctx([]));

    const launched = async (input, history) => {
      const call = { toolName: "subagent", input };
      await events.get("tool_call")(call, ctx(history ?? []));
      return call.input;
    };

    // The active preset comes from the model + thinking match, so the route is
    // stamped without anyone running /preset first.
    if ((await launched({ agent: "worker", task: "t" })).model !== "provA/worker-model:medium") {
      bad("the matched preset did not route the worker");
    }
    if ((await launched({ agent: "explorer", task: "t" })).model !== "provA/small-model:low") {
      bad("the matched preset did not route the explorer");
    }
    if ((await launched({ agent: "fixer", model: "provZ/other:low", task: "t" })).model !== "provZ/other:low") {
      bad("an explicit model was replaced");
    }
    if ("model" in (await launched({ agent: "no-such-role", task: "t" }))) bad("an unknown agent got a model");
    for (const input of [{ agent: "worker", action: "status" }, { agent: "worker", workflow: "wf" }]) {
      if ("model" in (await launched(input))) bad(`a run control call was stamped: ${JSON.stringify(input)}`);
    }
    const other = { toolName: "read", input: {} };
    await events.get("tool_call")(other, ctx([]));
    if ("model" in other.input) bad("a non-subagent tool call was patched");

    // An unknown name reports the valid ones and changes nothing.
    const before = api.changes.length;
    await commands.preset.handler("nope", ctx([]));
    if (api.changes.length !== before) bad("an unknown preset changed the session");
    const report = notices.at(-1) ?? "";
    if (!report.includes("free") || !report.includes("balanced")) bad(`unknown preset report lacks the names: ${report}`);

    // A known name switches the main session and every later child launch, and is
    // persisted as the custom entry the footer reads back.
    await commands.preset.handler("deepseek", ctx([]));
    if (!api.changes.includes("model:provA/big-model")) bad(`switch missed the main model: ${api.changes}`);
    if (!api.changes.includes("thinking:high")) bad(`switch missed the thinking level: ${api.changes}`);
    if ((await launched({ agent: "worker", task: "t" })).model !== "provB/worker-model:high") {
      bad("a later child kept the old preset");
    }
    const [entry] = api.entries;
    if (api.entries.length !== 1 || entry.type !== "lean-preset" || entry.data.name !== "deepseek") {
      bad(`/preset did not persist its choice: ${JSON.stringify(api.entries)}`);
    }
    if (!JSON.stringify(await commands.preset.getArgumentCompletions("d")).includes("deepseek")) {
      bad("no argument completions");
    }

    // A persisted choice outranks the route: free and deepseek share one
    // orchestrator route here, so without it neither child may be stamped.
    const twin = async (history) => {
      const fresh = stub(leanPreset);
      const twinCtx = ctx(history, { provider: "provA", id: "big-model" });
      await fresh.events.get("session_start")({}, twinCtx);
      const call = { toolName: "subagent", input: { agent: "worker", task: "t" } };
      await fresh.events.get("tool_call")(call, twinCtx);
      return call.input;
    };
    if ("model" in (await twin([]))) bad("an ambiguous route stamped a child model");
    if ((await twin([{ type: "custom", customType: "lean-preset", data: { name: "deepseek" } }])).model !== "provB/worker-model:high") {
      bad("the persisted preset was not restored");
    }

    // Without presets.json nothing is invented and /preset changes nothing.
    const bare = stub((await import("'"$bare"'/extensions/lean-preset/index.ts")).default);
    const bareCall = { toolName: "subagent", input: { agent: "worker" } };
    await bare.events.get("tool_call")(bareCall, ctx([]));
    if ("model" in bareCall.input) bad("missing presets.json invented a route");
    await bare.commands.preset.handler("free", ctx([]));
    if (bare.api.changes.length) bad("/preset switched models without presets.json");

    // The warning is about a file that cannot be read, never about an empty table.
    notices.length = 0;
    await bare.events.get("session_start")({}, ctx([]));
    if (!notices.some((n) => n.includes("no presets.json"))) bad("a missing presets.json did not warn");
    const empty = stub((await import("'"$empty"'/extensions/lean-preset/index.ts")).default);
    notices.length = 0;
    await empty.events.get("session_start")({}, ctx([]));
    if (notices.some((n) => n.includes("no presets.json"))) bad("an empty route table warned as if the file were missing");
    const broken = stub((await import("'"$broken"'/extensions/lean-preset/index.ts")).default);
    notices.length = 0;
    await broken.events.get("session_start")({}, ctx([]));
    if (!notices.some((n) => n.includes("no presets.json"))) bad("an unreadable presets.json did not warn");
  '
  [ "$status" -eq 0 ] || fail "pi /preset behavior checks failed: $output"
}
