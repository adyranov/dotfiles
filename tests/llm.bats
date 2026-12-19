#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# llm takes its engine from the rendered config and does its work with that
# engine's own tools, so every external command is a stub on PATH.
setup() {
  LLM="$REPO_ROOT/home/private_dot_local/exact_bin/executable_llm"
  STUB="$BATS_TEST_TMPDIR/bin"
  export STUB
  # The host's own shell exports would otherwise override the fixture paths.
  unset LLAMA_CPP_MODELS_PRESET OMLX_MODEL_DIR OMLX_CACHE_DIR
  mkdir -p "$STUB" "$BATS_TEST_TMPDIR/state" "$BATS_TEST_TMPDIR/config/llama.cpp"

  cat >"$STUB/hf" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB/hf.calls"
EOF
  cat >"$STUB/curl" <<'EOF'
#!/bin/sh
[ -n "${STUB_SERVER_UP:-}" ] && [ -f "$STUB_SERVER_UP" ] || exit 7
printf '{"data":[{"id":"fixture-model"}]}'
EOF
  cat >"$STUB/llama-server" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$STUB/llama-server.args"
: >"$STUB_SERVER_UP"
EOF
  chmod +x "$STUB"/*
  PATH="$STUB:$PATH"

  cat >"$BATS_TEST_TMPDIR/models.ini" <<'EOF'
version = 1
EOF
  cat >"$BATS_TEST_TMPDIR/config/local-llm.json" <<'EOF'
{
  "default_model": "qwen3.5-9b",
  "engine": "llamacpp",
  "models": [
    {
      "gguf": { "file": "Qwen3.5-9B-UD-Q6_K_XL.gguf", "repo": "unsloth/Qwen3.5-9B-GGUF" },
      "id": "qwen3.5-9b",
      "mlx": { "repo": "mlx-community/Qwen3.5-9B-OptiQ-4bit" }
    }
  ],
  "omlx_memory_guard_gb": 21,
  "port": 8321
}
EOF
  export LOCAL_LLM_CONFIG="$BATS_TEST_TMPDIR/config/local-llm.json"
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
  export XDG_CACHE_HOME="$BATS_TEST_TMPDIR/cache"
  export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
  cp "$BATS_TEST_TMPDIR/models.ini" "$XDG_CONFIG_HOME/llama.cpp/models.ini"
}

@test "pull downloads the configured engine's artifact, and llama.cpp without an engine" {
  run "$LLM" pull
  [ "$status" -eq 0 ] || fail "pull failed: $output"
  [ "$(cat "$STUB/hf.calls")" = "download unsloth/Qwen3.5-9B-GGUF Qwen3.5-9B-UD-Q6_K_XL.gguf" ] \
    || fail "a llama.cpp host pulled: $(cat "$STUB/hf.calls")"

  # A config that predates the engine key serves llama.cpp, not an error.
  rm -f "$STUB/hf.calls"
  jq 'del(.engine)' "$LOCAL_LLM_CONFIG" >"$BATS_TEST_TMPDIR/config/old.json"
  run env LOCAL_LLM_CONFIG="$BATS_TEST_TMPDIR/config/old.json" "$LLM" pull
  [ "$status" -eq 0 ] || fail "pull failed without an engine key: $output"
  [ "$(cat "$STUB/hf.calls")" = "download unsloth/Qwen3.5-9B-GGUF Qwen3.5-9B-UD-Q6_K_XL.gguf" ] \
    || fail "a config without an engine pulled: $(cat "$STUB/hf.calls")"

  rm -f "$STUB/hf.calls"
  jq '.engine = "omlx"' "$LOCAL_LLM_CONFIG" >"$BATS_TEST_TMPDIR/config/omlx.json"
  run env LOCAL_LLM_CONFIG="$BATS_TEST_TMPDIR/config/omlx.json" "$LLM" pull
  [ "$status" -eq 0 ] || fail "omlx pull failed: $output"
  [ "$(cat "$STUB/hf.calls")" = "download mlx-community/Qwen3.5-9B-OptiQ-4bit" ] \
    || fail "an omlx host pulled: $(cat "$STUB/hf.calls")"
}

# bats test_tags=slow
@test "status with no server reports not running and exits nonzero" {
  run "$LLM" status
  [ "$status" -ne 0 ] || fail "status exited 0 with no server"
  printf '%s' "$output" | grep -q 'not running' || fail "status said: $output"
}

# bats test_tags=slow
@test "serve on llama.cpp starts the host's model" {
  export STUB_SERVER_UP="$BATS_TEST_TMPDIR/server.up"
  run "$LLM" serve
  [ "$status" -eq 0 ] || fail "serve failed: $output"
  [ "$(cat "$STUB/llama-server.args")" = "--models-preset $XDG_CONFIG_HOME/llama.cpp/models.ini --models-max 1 --models-autoload --slot-save-path $XDG_CACHE_HOME/llama.cpp/slots --host 127.0.0.1 --port 8321" ] \
    || fail "serve ran llama-server with: $(cat "$STUB/llama-server.args")"
  grep -q 'qwen3.5-9b' <<<"$output" || fail "serve did not name the host model: $output"
}

@test "an unknown subcommand prints usage and exits 2" {
  run "$LLM" frobnicate
  [ "$status" -eq 2 ] || fail "unknown subcommand exited $status"
  printf '%s' "$output" | grep -q 'Usage: llm' || fail "no usage on an unknown subcommand: $output"
}

# The birch (work) profile's pi routes: Cursor writes, Copilot conducts, reviews and reads.
@test "the birch profile renders pi's work routes, each inside its account's models" {
  local out="$BATS_TEST_TMPDIR/birch-routes"
  mkdir -p "$out"
  render_with_data "$REPO_ROOT/home/private_dot_config/exact_pi/exact_agent/presets.json.tmpl" \
    "$out/presets.json" \
    '{"host":{"ai_accounts":["github-copilot","cursor"]},"toolchains":{"pi":true}}'

  # birch cannot run the default mapping, so `fast` — first in preset_order —
  # becomes its baseline, rendered as `default`.
  jq -e '
    .default.orchestrator == "github-copilot/gpt-6.2-sol:high"
    and .default.worker == "cursor/composer-2.5:medium"
    and .default.checker == "cursor/composer-2.5:medium"
    and .default.reviewer == "github-copilot/claude-sonnet-5.5:high"
    and .default.explorer == "github-copilot/gpt-6-luna:low"
    and .default.researcher == "github-copilot/gpt-6-luna:low"
  ' "$out/presets.json" >/dev/null \
    || fail "birch's rendered routes are not the work mapping: $(jq -c .default "$out/presets.json")"

  # Every rendered preset — the baseline and birch's fallbacks — routes each role
  # to a model the account's own list serves, so no route dies at launch.
  python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" "$out/presets.json" <<'PY' || fail "a rendered route names a model outside its account's models"
import json, pathlib, sys, tomllib

providers = tomllib.loads(pathlib.Path(sys.argv[1]).read_text())["ai"]["providers"]
presets = json.loads(pathlib.Path(sys.argv[2]).read_text())
problems = []
for preset, roles in presets.items():
    for role, ref in roles.items():
        account, _, model = ref.partition("/")
        model = model.partition(":")[0]
        served = set(providers.get(account, {}).get("enabled_models", []))
        if model not in served:
            problems.append(f"{preset}.{role}: {account}/{model} is not in {account}'s enabled_models")
if problems:
    sys.exit("\n".join(problems))
PY

  # Copilot's list is what Copilot lists: gemini-3.8-flash is gone.
  python3 - "$REPO_ROOT/home/.chezmoidata/ai/models.toml" <<'PY' || fail "github-copilot's enabled_models is not Copilot's list"
import pathlib, sys, tomllib

enabled = tomllib.loads(pathlib.Path(sys.argv[1]).read_text())["ai"]["providers"]["github-copilot"]["enabled_models"]
want = ["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol", "claude-sonnet-5.5", "claude-opus-5.5"]
if enabled != want:
    sys.exit(f"github-copilot enabled_models {enabled} is not {want}")
PY
}
