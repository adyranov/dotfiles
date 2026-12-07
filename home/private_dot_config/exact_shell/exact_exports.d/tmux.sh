# shellcheck shell=sh
# tmux creates its socket at $TMUX_TMPDIR/tmux-UID/default
export TMUX_TMPDIR="${XDG_DATA_HOME}/tmux"
