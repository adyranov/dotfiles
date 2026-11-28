# Zsh-only keybindings and ZLE navigation/editing widgets.
bindkey -e
WORDCHARS='*?_[]~=&;!#$%^(){}<>'

# Everyday navigation and editing keys.
bindkey '^[[H' beginning-of-line
bindkey '^[OH' beginning-of-line
bindkey '^[[1~' beginning-of-line
bindkey '^[[7~' beginning-of-line
bindkey '^[[F' end-of-line
bindkey '^[OF' end-of-line
bindkey '^[[4~' end-of-line
bindkey '^[[8~' end-of-line
bindkey '^[[3~' delete-char
bindkey '^[[Z' reverse-menu-complete

# Up/Down prefix-history search.
autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search
bindkey '^[[A' up-line-or-beginning-search
bindkey '^[OA' up-line-or-beginning-search
bindkey '^[[B' down-line-or-beginning-search
bindkey '^[OB' down-line-or-beginning-search

# Option/Alt word motion and deletion.
bindkey '^[[1;3D' backward-word
bindkey '^[b' backward-word
bindkey '^[[1;3C' forward-word
bindkey '^[f' forward-word
bindkey '^[^?' backward-kill-word
bindkey '^[^H' backward-kill-word

# Shift+arrow directory navigation widgets.
typeset -ga _dir_hist_back=()
typeset -ga _dir_hist_fwd=()

_dir_hist_chpwd() {
  # Explicit stack updates in the widgets below: chpwd must not push as well.
  [[ -n ${_dir_hist_skip-} ]] && return 0
  if [[ -n ${OLDPWD-} && $OLDPWD != "$PWD" ]]; then
    _dir_hist_back+=("$OLDPWD")
    _dir_hist_fwd=()
  fi
}
autoload -Uz add-zsh-hook
add-zsh-hook chpwd _dir_hist_chpwd

_zsh_cd_back() {
  ((${#_dir_hist_back} > 0)) || return 0
  local prev="$PWD" target="${_dir_hist_back[-1]}"
  local _dir_hist_skip=1
  builtin cd -- "$target" 2>/dev/null || return 0
  _dir_hist_back=("${_dir_hist_back[@]:0:-1}")
  _dir_hist_fwd+=("$prev")
  zle reset-prompt
}
zle -N _zsh_cd_back
bindkey '^[[1;2D' _zsh_cd_back

_zsh_cd_forward() {
  ((${#_dir_hist_fwd} > 0)) || return 0
  local prev="$PWD" target="${_dir_hist_fwd[-1]}"
  local _dir_hist_skip=1
  builtin cd -- "$target" 2>/dev/null || return 0
  _dir_hist_fwd=("${_dir_hist_fwd[@]:0:-1}")
  _dir_hist_back+=("$prev")
  zle reset-prompt
}
zle -N _zsh_cd_forward
bindkey '^[[1;2C' _zsh_cd_forward

_zsh_cd_up() {
  [[ $PWD == / ]] && return 0
  local prev="$PWD"
  local _dir_hist_skip=1
  builtin cd .. 2>/dev/null || return 0
  _dir_hist_back+=("$prev")
  _dir_hist_fwd=()
  zle reset-prompt
}
zle -N _zsh_cd_up
bindkey '^[[1;2A' _zsh_cd_up

_zsh_fzf_cd_child() {
  (($+commands[fzf])) || return 0
  local dir prev="$PWD"
  if (($+commands[fd])); then
    dir="$(fd --type d --hidden --follow --exclude .git 2>/dev/null | fzf --height=40% --reverse)"
  else
    dir="$(find . -mindepth 1 -maxdepth 4 -type d -not -path '*/.git*' 2>/dev/null | fzf --height=40% --reverse)"
  fi
  if [[ -n $dir ]]; then
    local _dir_hist_skip=1
    if builtin cd -- "$dir" 2>/dev/null; then
      _dir_hist_back+=("$prev")
      _dir_hist_fwd=()
    fi
  fi
  zle reset-prompt
}
zle -N _zsh_fzf_cd_child
bindkey '^[[1;2B' _zsh_fzf_cd_child

# Esc Esc toggles leading sudo.
_zsh_sudo_command_line() {
  [[ -z $BUFFER ]] && zle up-history
  if [[ $BUFFER == sudo\ * ]]; then
    BUFFER="${BUFFER#sudo }"
    ((CURSOR = CURSOR > 5 ? CURSOR - 5 : 0))
  else
    BUFFER="sudo $BUFFER"
    ((CURSOR += 5))
  fi
}
zle -N _zsh_sudo_command_line
bindkey '^[^[' _zsh_sudo_command_line
