# Plugins (fzf-tab after compinit, syntax-highlighting last); they track upstream latest.
_zplugins="$ZDOTDIR/plugins"
[[ -r "${_zplugins}/fzf-tab/fzf-tab.plugin.zsh" ]] && . "${_zplugins}/fzf-tab/fzf-tab.plugin.zsh"
if [[ -r "${_zplugins}/zsh-autosuggestions/zsh-autosuggestions.zsh" ]]; then
  . "${_zplugins}/zsh-autosuggestions/zsh-autosuggestions.zsh"
fi
[[ -r "$ZDOTDIR/catppuccin-mocha-zsh-syntax-highlighting.zsh" ]] && . "$ZDOTDIR/catppuccin-mocha-zsh-syntax-highlighting.zsh"
[[ -r "${_zplugins}/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh" ]] && . "${_zplugins}/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"
unset _zplugins
