# Shared helpers for repo-only dotfiles Bats suites.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

fail() {
  printf '%s\n' "$*" >&2
  return 1
}

# A plain function, not bats-assert: every test re-sources this file, and
# loading that library per test cost the fast tier its time budget.
assert() {
  "$@" || fail "assertion failed: $*"
}

assert_equal() {
  [ "$1" = "$2" ] || fail "expected '$2', got '$1'"
}

assert_symlink_resolves() {
  local link="$1" expected="$2" actual
  assert [ -L "$link" ] || return 1
  assert [ -e "$link" ] || return 1
  actual="$(readlink -f "$link")"
  assert_equal "$actual" "$(readlink -f "$expected")"
}

# An empty config for the render helpers: --override-data merges into the
# operator's own ~/.config/chezmoi/chezmoi.yaml, so a fixture that means "pi only"
# would otherwise inherit whatever harness the live host enables.
render_config() {
  local cfg="$BATS_TEST_TMPDIR/chezmoi.toml"
  [ -f "$cfg" ] || printf '[data]\n' >"$cfg"
  printf '%s' "$cfg"
}

# The override is JSON or a path to a JSON file; it reaches chezmoi as a file
# either way, so no fixture has to survive shell quoting.
override_data_file() {
  local override="$1" file="$BATS_TEST_TMPDIR/override-data.json"
  if [ -f "$override" ]; then
    printf '%s' "$override"
    return 0
  fi
  printf '%s' "$override" >"$file"
  printf '%s' "$file"
}

# Render a chezmoi source template against an optional host override JSON.
render_with_data() {
  local src="$1" out="$2" override="${3:-}"
  if [ -n "$override" ]; then
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --override-data-file "$(override_data_file "$override")" -f "$src" >"$out"
  else
    chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template -f "$src" >"$out"
  fi
}

# Render a chezmoi modify_ template with sample existing file content on stdin.
render_modify_with_stdin() {
  local src="$1" stdin_data="$2" out="$3" override="${4:-}"
  if [ -n "$override" ]; then
    printf '%s' "$stdin_data" | chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --with-stdin --override-data-file "$(override_data_file "$override")" -f "$src" >"$out"
  else
    printf '%s' "$stdin_data" | chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template --with-stdin -f "$src" >"$out"
  fi
}

# Return 0 if the named toolchain is enabled in chezmoi data, 1 otherwise.
toolchain_enabled() {
  local name="$1"
  [ "$(chezmoi --source "$REPO_ROOT" data | jq -r --arg t "$name" '.toolchains[$t] // false')" = "true" ]
}

# Require a CLI binary: fail in CI when its toolchain is enabled (or no toolchain
# gate is given); skip locally when absent.
require_cmd() {
  local bin="$1" tc="${2:-}"
  if command -v "$bin" >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "${CI:-}" ] && { [ -z "$tc" ] || toolchain_enabled "$tc"; }; then
    fail "$bin is required in CI but not found on PATH"
  fi
  skip "$bin not installed"
}
