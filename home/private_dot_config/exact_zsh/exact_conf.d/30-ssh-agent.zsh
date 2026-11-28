# Quiet ssh-agent startup and YubiKey identity loading (gpg-agent starts on demand).
export GPG_TTY=$TTY
if (( $+commands[ssh-agent] )) && [[ -z ${AGENT_SANDBOX-} ]]; then
  _ssh_agent_alive() {
    [[ -n ${SSH_AUTH_SOCK-} ]] || return 1
    ssh-add -l >/dev/null 2>&1
    [ $? -ne 2 ]
  }
  # Honor an inherited SSH_AUTH_SOCK for forwarded SSH sessions and non-macOS
  # hosts (containers, WSL, GNOME Keyring); on local macOS, launchd's
  # /usr/bin/ssh-agent (~/.ssh/agent/s.*.local.*) fails FIDO2 ED25519-SK
  # signing, so always use the $PATH ssh-agent in ssh-agent.env.
  if [[ $OSTYPE == darwin* && -z ${SSH_CONNECTION-} ]] || ! _ssh_agent_alive; then
    _ssh_env="${_shell_data}/ssh-agent.env"
    unset SSH_AUTH_SOCK SSH_AGENT_PID
    if [[ -r $_ssh_env ]]; then
      . "$_ssh_env" >/dev/null 2>&1 || true
    fi
    if ! _ssh_agent_alive; then
      (umask 077 && ssh-agent -s >"$_ssh_env" </dev/null 3>&-) 2>/dev/null || true
      [[ -r $_ssh_env ]] && . "$_ssh_env" >/dev/null 2>&1 || true
    fi
    unset _ssh_env
  fi
  _ssh_rc=0
  _ssh_loaded="$(ssh-add -L 2>/dev/null)" || _ssh_rc=$?
  if [ "$_ssh_rc" -eq 0 ] || [ "$_ssh_rc" -eq 1 ]; then
    for _yk in "$HOME/.ssh/id_yk_blue" "$HOME/.ssh/id_yk_green"; do
      [[ -r $_yk ]] || continue
      _yk_match=""
      if [[ -r "${_yk}.pub" ]]; then
        IFS=' ' read -r _ _yk_match _ <"${_yk}.pub" || true
      elif (( $+commands[ssh-keygen] )); then
        _yk_match="$(ssh-keygen -y -P '' -f "$_yk" 2>/dev/null | awk '{print $2}')"
      fi
      if [[ -n $_yk_match ]]; then
        [[ $_ssh_loaded == *"$_yk_match"* ]] || ssh-add -q "$_yk" || true
      elif [ "$_ssh_rc" -eq 1 ]; then
        ssh-add -q "$_yk" || true
      fi
    done
    unset _yk _yk_match
  fi
  unset _ssh_loaded _ssh_rc
  unfunction _ssh_agent_alive
fi
