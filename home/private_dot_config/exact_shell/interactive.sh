# shellcheck shell=sh
# Shared interactive shell setup for zsh and bash.

if [ -n "${ZSH_VERSION:-}" ]; then
  _sh="zsh"
elif [ -n "${BASH_VERSION:-}" ]; then
  _sh="bash"
else
  return 0
fi

_cfg="${XDG_CONFIG_HOME:-$HOME/.config}"

# shellcheck source=/dev/null
[ -r "$_cfg/shell/exports.sh" ] && . "$_cfg/shell/exports.sh"
# shellcheck source=/dev/null
[ -r "$_cfg/shell/functions.sh" ] && . "$_cfg/shell/functions.sh"
# shellcheck source=/dev/null
[ -r "$_cfg/shell/aliases.sh" ] && . "$_cfg/shell/aliases.sh"

_data="${XDG_DATA_HOME:-$HOME/.local/share}"

# Source a tool's init script from a cache under $XDG_DATA_HOME (never ~/.cache:
# agents can write there). The first line records the binary path; the cache is
# rebuilt when that path changes or the binary is newer.
# Usage: _source_cached_init <tool> <shell> <command...>
_source_cached_init() {
  _ci_tool="$1"
  _ci_sh="$2"
  shift 2
  _ci_bin="$(command -v "$_ci_tool" 2>/dev/null)" || return 0
  # Key on args and carapace env too, so edits to the init calls invalidate.
  _ci_key="# cmd: $* bridges:${CARAPACE_BRIDGES-} excludes:${CARAPACE_EXCLUDES-} bin: ${_ci_bin}"
  _ci_dir="${_data}/shell/init"
  _ci_file="${_ci_dir}/${_ci_tool}.${_ci_sh}"
  _ci_first=""
  [ -r "$_ci_file" ] && { IFS= read -r _ci_first <"$_ci_file" || true; }
  # shellcheck disable=SC3013
  if [ -r "$_ci_file" ] && [ "$_ci_first" = "$_ci_key" ] && [ ! "$_ci_bin" -nt "$_ci_file" ]; then
    # shellcheck source=/dev/null
    . "$_ci_file"
  else
    [ -d "$_ci_dir" ] || { mkdir -p "$_ci_dir" && chmod 700 "${_ci_dir%/init}"; } 2>/dev/null
    _ci_tmp="${_ci_file}.tmp.$$"
    # Inner group's redirect target may be denied (agent sandboxes); zsh reports
    # redirect failures on the shell's stderr, so the outer 2>/dev/null must wrap it.
    if { { printf '%s\n' "$_ci_key" && "$@"; } >"$_ci_tmp"; } 2>/dev/null && [ -s "$_ci_tmp" ]; then
      mv -f "$_ci_tmp" "$_ci_file"
      # shellcheck source=/dev/null
      . "$_ci_file"
    else
      rm -f "$_ci_tmp" 2>/dev/null
      eval "$("$@")"
    fi
  fi
  unset _ci_tool _ci_sh _ci_bin _ci_key _ci_dir _ci_file _ci_first _ci_tmp
}
_source_cached_init starship "$_sh" starship init "$_sh"
_source_cached_init zoxide "$_sh" zoxide init "$_sh" --cmd cd
_source_cached_init direnv "$_sh" direnv hook "$_sh"

_can_modern=0
# shellcheck disable=SC3028
if [ "$_sh" = "zsh" ] || [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
  _can_modern=1
fi

if [ "$_can_modern" -eq 1 ]; then
  _source_cached_init atuin "$_sh" atuin init "$_sh" --disable-up-arrow
  if command -v carapace >/dev/null 2>&1; then
    [ -d "$_data/shell/cache" ] || { mkdir -p "$_data/shell/cache" && chmod 700 "$_data/shell"; }
    # CARAPACE_BRIDGES/EXCLUDES are exported by exports.sh (sourced above), before any cached init.
    _source_cached_init carapace "$_sh" env XDG_CACHE_HOME="$_data/shell/cache" carapace _carapace "$_sh"
  fi
fi

unset -f _source_cached_init
unset _sh _cfg _data _can_modern
