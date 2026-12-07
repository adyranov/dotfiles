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
