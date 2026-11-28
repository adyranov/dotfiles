# Shared exports, aliases, functions, and cross-shell tool inits.
[[ -r "${_xdg_config}/shell/interactive.sh" ]] && . "${_xdg_config}/shell/interactive.sh"

# Completion styling and fzf-tab theme (after compinit and LS_COLORS).
[[ -n ${LS_COLORS-} ]] && zstyle ':completion:*' list-colors ${(s.:.)LS_COLORS}
zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}' 'r:|[._-]=* r:|=*' 'l:|=* r:|=*'
zstyle ':completion:*:descriptions' format '[%d]'
zstyle ':fzf-tab:*' fzf-flags --prompt='» ' --pointer='▶' --marker='✓ '
(($+commands[eza])) && zstyle ':fzf-tab:complete:cd:*' fzf-preview 'eza -1 --color=always $realpath'
[[ -r "$ZDOTDIR/catppuccin-fzf-mocha.sh" ]] && . "$ZDOTDIR/catppuccin-fzf-mocha.sh"
