#!/usr/bin/env sh
# HISTFILE moved to ~/.local/share/bash/history. Merge ~/.bash_history in front
# of the new file and prune the source. Never overwrite.
set -eu

dst_dir="${XDG_DATA_HOME:-$HOME/.local/share}/bash"
src="$HOME/.bash_history"
[ -f "$src" ] || exit 0
mkdir -p "$dst_dir" && chmod 700 "$dst_dir"
if [ ! -f "$dst_dir/history" ]; then
  mv "$src" "$dst_dir/history"
elif [ -s "$src" ]; then
  tmp="$dst_dir/history.tmp.$$"
  (
    umask 077
    cat "$src" "$dst_dir/history" >"$tmp"
  ) && mv "$tmp" "$dst_dir/history" && rm -f "$src"
else
  rm -f "$src"
fi
