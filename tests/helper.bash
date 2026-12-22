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

# chezmoi data for this host, from the empty config: every call carries --config
# so no suite can fall back to the operator's ~/.config/chezmoi/chezmoi.yaml.
# A jq filter may follow and gets the whole data document; stdout is the jq output.
chezmoi_data() {
  local json
  # A render that fails is not an empty document a caller reads as data.
  json="$(chezmoi --config "$(render_config)" --source "$REPO_ROOT" data)" || return 1
  if [ "$#" -eq 0 ]; then
    printf '%s' "$json"
  else
    jq "$@" <<<"$json"
  fi
}

# A scratch destination directory. chezmoi defaults it to $HOME, so an init or a
# managed walk needs it named explicitly to stay off the operator's tree.
chezmoi_dest() {
  local dest="$BATS_TEST_TMPDIR/dest"
  mkdir -p "$dest"
  printf '%s' "$dest"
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

# The agent launcher source is a chezmoi template; render it so the suites
# exercise the same script `chezmoi apply` deploys. The render is cached per
# file, so every test in the file pays it once; the move is atomic, so a reader
# never sees a half-written launcher.
agent_bin() {
  local out="$BATS_FILE_TMPDIR/agent"
  if [ ! -x "$out" ]; then
    local tmp
    tmp="$(mktemp "$out.XXXXXX")"
    render_with_data "$REPO_ROOT/home/private_dot_local/exact_bin/executable_agent.tmpl" "$tmp" >/dev/null ||
      fail "the launcher template failed to render"
    chmod +x "$tmp"
    mv "$tmp" "$out"
  fi
  printf '%s' "$out"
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

# Data of the applied machine: chezmoi's config it wrote on the last apply.
# A chezmoi call against that file would run its hooks, so the data section is
# read with yq and filtered with jq; a missing file fails cleanly. $1 is a jq
# filter over the data document.
applied_data() {
  local cfg="${XDG_CONFIG_HOME:-$HOME/.config}/chezmoi/chezmoi.yaml" data
  [ -r "$cfg" ] || {
    printf '%s\n' "applied_data: no applied chezmoi config at $cfg" >&2
    return 1
  }
  data="$(yq -o=json '.data // {}' "$cfg")" || return 1
  jq "$@" <<<"$data"
}

# Return 0 if the named toolchain is enabled on the applied machine, 1 otherwise.
# The gate decides which applied config roots a caller checks, so it has to agree
# with what that machine applied, which is not the data of this source tree: that
# data carries no toolchains and a render's host key is not this machine's.
toolchain_enabled() {
  [ "$(applied_data -c '.toolchains' | jq -r --arg t "$1" '.[$t] // false')" = "true" ]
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
