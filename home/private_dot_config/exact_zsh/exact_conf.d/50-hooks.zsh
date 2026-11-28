# Zsh prompt and terminal hooks (tmux OSC 133/7 + Starship transient prompt).
autoload -Uz add-zsh-hook add-zle-hook-widget

# Raw unwrapped OSC 133 and OSC 7 inside tmux (Ghostty's injected integration
# does not reach shells started by tmux).
if [[ -n ${TMUX-} ]]; then
  # RFC 3986 percent-encoding: a crafted directory name must not inject
  # escape sequences into tmux (fast path for plain paths).
  _tmux_osc7_path() {
    [[ $PWD != *[!a-zA-Z0-9._~/-]* ]] && print -rn -- "$PWD" && return 0
    emulate -L zsh
    setopt nomultibyte # encode UTF-8 bytes, not code points
    local out= c
    for c in ${(s::)PWD}; do
      [[ $c == [a-zA-Z0-9._~/-] ]] && out+=$c || out+=$(printf '%%%02X' "'$c")
    done
    print -rn -- "$out"
  }

  _tmux_osc_precmd() {
    local _rc=$?
    printf '\e]133;D;%s\a' "$_rc"
    printf '\e]7;file://%s%s\a' "${HOST:-localhost}" "$(_tmux_osc7_path)"
    printf '\e]133;A\a'
  }
  _tmux_osc_preexec() {
    printf '\e]133;C\a'
  }
  add-zsh-hook precmd _tmux_osc_precmd
  add-zsh-hook preexec _tmux_osc_preexec
fi

# Transient prompt: collapse previous prompts to a plain ❯ on accept-line.
_zsh_transient_precmd() {
  PROMPT="$_starship_saved_prompt"
}

_zsh_transient_line_finish() {
  PROMPT='%F{magenta}❯%f '
  zle reset-prompt
}

add-zle-hook-widget line-finish _zsh_transient_line_finish
add-zsh-hook precmd _zsh_transient_precmd
