# Shared helpers for repo-only dotfiles Bats suites.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

# Resolve a Bats library installed as a repo mise tool without hard-coding the
# data dir, so CI and a custom MISE_DATA_DIR both find it.
bats_lib_dir() {
  local pkg="$1" root
  root="$(mise where "npm:$pkg" 2>/dev/null)" || {
    printf 'bats library %s is not installed: run mise install\n' "$pkg" >&2
    return 1
  }
  if [ ! -f "$root/node_modules/$pkg/load.bash" ]; then
    printf 'bats library %s is missing from %s: run mise install\n' "$pkg" "$root/node_modules" >&2
    return 1
  fi
  printf '%s' "$root/node_modules"
}

_bats_support="$(bats_lib_dir bats-support)" || exit 1
_bats_assert="$(bats_lib_dir bats-assert)" || exit 1
BATS_LIB_PATH="$_bats_support:$_bats_assert${BATS_LIB_PATH:+:$BATS_LIB_PATH}"
export BATS_LIB_PATH
unset _bats_support _bats_assert
bats_load_library bats-support
bats_load_library bats-assert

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
