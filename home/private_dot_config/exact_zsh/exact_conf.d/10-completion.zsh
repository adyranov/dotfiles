# Completion initialization (dump outside ~/.cache). -u: shared runner images
# ship group-writable site dirs; without it compinit aborts on non-tty shells.
_zdump="${_shell_data}/zcompdump"
autoload -Uz compinit
if [[ ! -w $_shell_data ]]; then
  compinit -u -D
else
  _zfresh=(${_zdump}(Nmh-24))
  if (($#_zfresh)); then
    compinit -u -C -d "$_zdump"
  else
    compinit -u -d "$_zdump"
  fi
  unset _zfresh
fi
unset _zdump
