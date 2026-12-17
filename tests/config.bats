#!/usr/bin/env bats
# bats file_tags=suite:config

load 'helper'

# A zsh whose startup sees the fake ssh in $BATS_TEST_TMPDIR/bin: HOME, ZDOTDIR
# and XDG point at a scratch tree whose entries link to the real config, plus a
# generated .zshenv that sources the real exports and re-prepends the fakes
# (brew shellenv would otherwise shadow them). Prints the fake HOME.
ssh_fixture() {
  local home="$BATS_TEST_TMPDIR/ssh-home" f b
  mkdir -p "$home/.config/zsh" "$home/.ssh" "$home/.local/share/shell" "$BATS_TEST_TMPDIR/bin"
  for f in "$HOME/.config/zsh"/* "$HOME/.config/zsh"/.[!.]*; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    [ "$b" = ".zshenv" ] && continue
    ln -sf "$f" "$home/.config/zsh/$b"
  done
  for f in "$HOME/.config"/* "$HOME/.config"/.[!.]*; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    [ "$b" = "zsh" ] && continue
    ln -sf "$f" "$home/.config/$b"
  done
  cat >"$home/.config/zsh/.zshenv" <<SH
. "$HOME/.config/zsh/.zshenv"
export ZDOTDIR="$home/.config/zsh"
export FAKE_ZSHENV_SHIM=1
[ -n "\${FAKE_OSTYPE:-}" ] && OSTYPE="\$FAKE_OSTYPE"
path=("$BATS_TEST_TMPDIR/bin" \$path)
hash -r
# Functions, not just PATH shims: interactive init may reorder PATH (brew
# shellenv), but a defined function always wins over the external.
ssh-add() {
  printf '%s\n' "\$*" >>"\$FAKE_SSH_ADD_LOG"
  case "\${1:-}" in
    -l|-L)
      if [ -n "\${FAKE_SSH_AGENT_UP:-}" ] && [ -f "\${FAKE_SSH_AGENT_UP}" ]; then return 1; fi
      if [ "\${FAKE_SSH_ADD_RC:-1}" -eq 0 ] && [ -n "\${FAKE_SSH_ADD_LIST:-}" ]; then
        printf '%s\n' "\$FAKE_SSH_ADD_LIST"
      fi
      return "\${FAKE_SSH_ADD_RC:-1}"
      ;;
  esac
  return 0
}
ssh-agent() {
  echo called >>"\$FAKE_SSH_AGENT_LOG"
  [ -z "\${FAKE_SSH_AGENT_UP:-}" ] || : >"\${FAKE_SSH_AGENT_UP}"
  printf 'SSH_AUTH_SOCK=/tmp/fake-agent.sock; export SSH_AUTH_SOCK;\n'
}
SH
  [ ! -f "$HOME/.local/share/shell/zcompdump" ] || cp "$HOME/.local/share/shell/zcompdump" "$home/.local/share/shell/zcompdump"
  : >"$home/.ssh/id_yk_blue"
  # The .pub blob is what the real file exposes to match a loaded key; without it
  # every "is the YubiKey already loaded" assertion passes for the wrong reason.
  printf 'sk-ssh-ed25519@openssh.com AAAA_YK_BLUE_BLOB test\n' >"$home/.ssh/id_yk_blue.pub"
  printf '%s\n' "$home"
}

# bats test_tags=slow
@test "tmux config is framework-free and loads in an isolated server" {
  local conf="$REPO_ROOT/home/private_dot_config/exact_tmux/tmux.conf"
  assert [ -f "$conf" ]
  ! grep -rqiE --exclude-dir=.git 'gpakosz|tmux_conf_' "$REPO_ROOT/home" || fail "legacy tmux framework reference under home/"

  command -v tmux >/dev/null 2>&1 || skip "tmux not installed"
  # The plugin manager stays out: TPM would need an external and a runtime the plain
  # file has no business fetching.
  ! grep -qE '^\s*(set -g @plugin|run .*tpm)' "$conf" || fail "tmux.conf still wires the plugin manager"
  local sock="ceconf-$$-$RANDOM"
  run tmux -L "$sock" -f "$conf" new-session -d
  local load_status="$status" load_output="$output"
  tmux -L "$sock" list-windows >/dev/null 2>&1 || load_status=1
  [ "$load_status" -eq 0 ] || { tmux -L "$sock" kill-server 2>/dev/null || true; fail "tmux rejected $conf: $load_output"; }

  # The keys and settings oh-my-tmux used to supply, asserted through the running
  # server rather than grep: a bind that tmux dropped would still be in the file.
  keys() { tmux -L "$sock" list-keys -T "$1" "$2" 2>/dev/null; }
  grep -qF 'split-window -h -c "#{pane_current_path}"' <<<"$(keys prefix _)" || fail "prefix _ does not split in the pane's directory"
  grep -qF 'split-window -v -c "#{pane_current_path}"' <<<"$(keys prefix -)" || fail "prefix - does not split in the pane's directory"
  grep -qF 'select-pane -L' <<<"$(keys prefix h)" || fail "prefix h is not bound to select-pane -L"
  grep -qF 'resize-pane -R 2' <<<"$(keys prefix L)" || fail "prefix L is not bound to resize-pane -R 2"
  grep -qF 'copy-mode' <<<"$(keys prefix Enter)" || fail "prefix Enter does not enter copy mode"
  grep -qF 'begin-selection' <<<"$(keys copy-mode-vi v)" || fail "copy-mode-vi v does not begin a selection"
  grep -qF 'copy-selection-and-cancel' <<<"$(keys copy-mode-vi y)" || fail "copy-mode-vi y does not copy to the clipboard"
  grep -qF 'main-pane-height 60' <<<"$(keys prefix m)" || fail "prefix m lost the user's main-horizontal binding"
  # source-file only expands a format path with -F; without it reload looks for a
  # literal file named #{config_files}.
  grep -qF 'source-file -F "#{config_files}"' <<<$(keys prefix r) || fail "prefix r does not reload the config with -F"
  escape_time="$(tmux -L "$sock" show-options -s escape-time 2>/dev/null)"
  [[ "$escape_time" == "escape-time 10" ]] || fail "escape-time is not 10: $escape_time"
  tmux -L "$sock" kill-server 2>/dev/null || true
}

# bats test_tags=slow
@test "Nerd Font installs on a desktop host and never on an ephemeral one" {
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin"]},"interactive":true,"personal_apps":true,"restricted":false,"type":"desktop"},"toolchains":{}}' \
    -f "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  [ "$status" -eq 0 ] || fail "desktop Brewfile render failed: $output"
  [[ "$output" == *'cask "font-meslo-lg-nerd-font"'* ]] || fail "desktop host is missing the Nerd Font cask"

  # An interactive container still counts as ephemeral: the mode axis alone let
  # the font through, so the type axis has to decide.
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"archlinux","layers":["archlinux"]},"interactive":true,"personal_apps":true,"restricted":false,"type":"ephemeral"},"toolchains":{}}' \
    -f "$REPO_ROOT/home/.chezmoiscripts/os/archlinux/run_onchange_before_20_install.sh.tmpl"
  [ "$status" -eq 0 ] || fail "ephemeral archlinux install render failed: $output"
  [[ "$output" != *"ttf-meslo-nerd"* ]] || fail "ephemeral host must not install the Nerd Font"
}

@test "git config sets expected core defaults" {
  [ "$(git config --file "$HOME/.config/git/config" --includes init.defaultBranch)" = "main" ]
  [ "$(git config --file "$HOME/.config/git/config" --includes pull.rebase)" = "true" ]
  [ "$(git config --file "$HOME/.config/git/config" --includes diff.algorithm)" = "histogram" ]
}

@test "shell exports and zsh modules parse cleanly, and the gated completions follow their toolchain" {
  sh -n "$HOME/.config/shell/exports.sh"
  sh -n "$HOME/.config/shell/interactive.sh"
  sh -n "$HOME/.config/shell/aliases.sh"
  sh -n "$HOME/.config/shell/functions.sh"
  # nono's built-in policy denies the home-root stubs to agents.
  [ ! -r "$HOME/.bashrc" ] || bash -n "$HOME/.bashrc"
  [ ! -r "$HOME/.bash_profile" ] || bash -n "$HOME/.bash_profile"
  bash -n "$HOME/.config/bash/bashrc"
  zsh -fn "$HOME/.config/zsh/.zshenv"
  zsh -fn "$HOME/.config/zsh/.zshrc"
  local zconf_count=0 zconf
  for zconf in "$HOME/.config/zsh/conf.d"/*.zsh; do
    [ -f "$zconf" ] || continue
    zconf_count=$((zconf_count + 1))
    zsh -fn "$zconf"
  done
  [ "$zconf_count" -gt 0 ] || fail "no zsh conf.d modules found"

  # _agent and kubesess are gated in home/.chezmoiignore.tmpl on the agent and
  # kubernetes toolchains; off means the target is not applied. The applied
  # config decides, and source data carries no toolchains.
  local data
  data="$(applied_data '.' || true)"
  if [ "$(printf '%s' "$data" | jq -r '[.toolchains.pi, .toolchains.claude] | any')" = "true" ]; then
    assert [ -f "$HOME/.config/zsh/completions/_agent" ]
    zsh -fn "$HOME/.config/zsh/completions/_agent"
  fi
  if [ "$(printf '%s' "$data" | jq -r '.toolchains.kubernetes // false')" = "true" ]; then
    assert [ -f "$HOME/.config/shell/functions.d/kubesess" ]
    bash -n "$HOME/.config/shell/functions.d/kubesess"
  fi
}

# bats test_tags=slow
@test "zsh starts with no legacy framework and writes nothing to stderr" {
  ! grep -rqiE --exclude-dir=plugins --exclude='*.zwc' 'z4h|zsh4humans|p10k|ohmyzsh' "$HOME/.config/zsh" \
    || fail "legacy framework reference found under ~/.config/zsh"
  local err_out
  err_out="$(TERM=vt100 zsh -ic exit 2>&1 >/dev/null || true)"
  [ -z "$err_out" ] || fail "zsh -ic exit wrote to stderr: $err_out"
}

# bats test_tags=slow
@test "zsh binds its keys, sets its directory options, and runs its sudo/copy widgets" {
  # Sequence-specific: stock emacs also binds M-b/M-f, so only the exact
  # reported sequence lines prove our (lowercase) bindings are in place.
  local shell_cfg_out
  shell_cfg_out="$(env -u TMUX zsh -ic '
    for kseq in "^[b" "^[f" "^[[1;3D" "^[[1;3C" "^[[H" "^[[F" "^[[3~" "^[[Z"; do
      print -r -- "bk:${kseq}:$(bindkey "$kseq")"
    done
    _all_bk="$(bindkey)"
    [[ "$_all_bk" == *"up-line-or-beginning-search"* ]] && print -r -- "bk_up=1"
    [[ "$_all_bk" == *"_zsh_cd_back"* ]] && print -r -- "bk_back=1"
    [[ "$_all_bk" == *"_zsh_cd_up"* ]] && print -r -- "bk_cd_up=1"
    print -r -- "wc=$WORDCHARS"
    print -r -- "opts=${options[autocd]}:${options[autopushd]}:${options[pushdignoredups]}:${options[pushdminus]}"
    print -r -- "dots=${galiases[...]:-}"
    BUFFER="ls -la"; CURSOR=0; _zsh_sudo_command_line; print -r -- "sudo_on=$BUFFER:$CURSOR"
    CURSOR=0; _zsh_sudo_command_line; print -r -- "sudo_off=$BUFFER:$CURSOR"
    _clip_buf=""; _clip_rc=0
    _clipcopy() { _clip_buf="$(cat)"; return "$_clip_rc"; }
    copypath /; print -r -- "cp_root=$_clip_buf:$?"
    _clip_rc=7; copypath .; print -r -- "cp_fail=$?"
  ' 2>&1)"
  [ -n "$shell_cfg_out" ] || fail "zsh produced no probe output"

  local kseq kwidget
  for kseq in '^[b' '^[f' '^[[1;3D' '^[[1;3C' '^[[H' '^[[F' '^[[3~' '^[[Z'; do
    case "$kseq" in
      '^[b'|'^[[1;3D') kwidget=backward-word ;;
      '^[f'|'^[[1;3C') kwidget=forward-word ;;
      '^[[H') kwidget=beginning-of-line ;;
      '^[[F') kwidget=end-of-line ;;
      '^[[3~') kwidget=delete-char ;;
      '^[[Z') kwidget=reverse-menu-complete ;;
    esac
    [[ "$shell_cfg_out" == *"bk:${kseq}:\"${kseq}\" ${kwidget}"* ]] \
      || fail "expected bindkey '$kseq' -> $kwidget in: $shell_cfg_out"
  done
  [[ "$shell_cfg_out" == *"bk_up=1"* ]] || fail "missing up-line-or-beginning-search binding"
  [[ "$shell_cfg_out" == *"bk_back=1"* ]] || fail "missing _zsh_cd_back binding"
  [[ "$shell_cfg_out" == *"bk_cd_up=1"* ]] || fail "missing _zsh_cd_up binding"

  local wc_val
  wc_val="$(printf '%s\n' "$shell_cfg_out" | sed -n 's/^wc=//p')"
  [[ -n "$wc_val" && "$wc_val" != *[./-]* ]] || fail "WORDCHARS should exclude /, -, .: $wc_val"
  [[ "$shell_cfg_out" == *"opts=on:on:on:on"* ]] || fail "missing directory options: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"dots=../.."* ]] || fail "missing ... global alias: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"sudo_on=sudo ls -la:5"* ]] || fail "sudo toggle on failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"sudo_off=ls -la:0"* ]] || fail "sudo toggle off at col 0 failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"cp_root=/:0"* ]] || fail "copypath / failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"cp_fail=7"* ]] || fail "copypath did not preserve _clipcopy exit status: $shell_cfg_out"

  local promoted_path
  promoted_path="$(PATH="/usr/bin:/bin:$HOME/.local/bin" zsh -ic 'print -r -- "$PATH"' </dev/null)"
  [[ ":$promoted_path:" == *":$HOME/.local/bin:"*":/usr/bin:"* ]] || fail "expected ~/.local/bin promoted ahead of /usr/bin: $promoted_path"
}

# bats test_tags=slow
@test "zsh expands an abbreviation only in command position" {
  [ -r "$HOME/.config/zsh/conf.d/60-abbr.zsh" ] || skip "abbreviations not applied"
  local expected_count abbr_out
  expected_count="$(grep -cE '^[^#=]+=' "$REPO_ROOT/home/private_dot_config/exact_zsh/private_abbreviations")"
  abbr_out="$(env -u TMUX zsh -ic '
    zle() { :; }
    print -r -- "count=${#_abbr_map}"
    print -r -- "gst=${_abbr_map[gst]:-}"
    print -r -- "czs=${_abbr_map[czs]:-}"
    print -r -- "drm!=${_abbr_map[drm!]:-}"
    print -r -- "kge=${_abbr_map[kge]:-}"
    print -r -- "x=${_abbr_map[x]:-}"
    print -r -- "legacy=$(( ${+_abbr_map[d64]} + ${+_abbr_map[e64]} + ${+_abbr_map[ef64]} ))"
    LBUFFER="gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e1=$LBUFFER"
    LBUFFER="echo gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e2=$LBUFFER"
    LBUFFER="ls && gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e3=$LBUFFER"
    LBUFFER="'\''gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e4=$LBUFFER"
    LBUFFER="gst"; RBUFFER=""; _abbr_no_expand_space; print -r -- "e5=$LBUFFER"
    LBUFFER="(gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e6=$LBUFFER"
    LBUFFER="time gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e8=$LBUFFER"
    LBUFFER="! gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e9=$LBUFFER"
    LBUFFER="git gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e10=$LBUFFER"
  ' 2>&1)"
  [[ "$abbr_out" == *"count=$expected_count"* ]] || fail "expected $expected_count abbreviations: $abbr_out"
  [[ "$abbr_out" == *"gst=git status"* ]] || fail "expected gst -> git status: $abbr_out"
  [[ "$abbr_out" == *'czs=cd $(chezmoi source-path)'* ]] || fail "expected czs -> cd \$(chezmoi source-path): $abbr_out"
  [[ "$abbr_out" == *'drm!=docker container rm -f'* ]] || fail "expected drm! -> docker container rm -f: $abbr_out"
  [[ "$abbr_out" == *'kge=kubectl get events --sort-by=".lastTimestamp"'* ]] || fail "expected a value containing = to load intact: $abbr_out"
  [[ "$abbr_out" == *"x=ouch decompress"* ]] || fail "expected x -> ouch decompress: $abbr_out"
  [[ "$abbr_out" == *"legacy=0"* ]] || fail "orphaned encode64 abbreviations still present: $abbr_out"
  [[ "$abbr_out" == *"e1=git status "* ]] || fail "Space did not expand gst: $abbr_out"
  [[ "$abbr_out" == *"e2=echo gst "* ]] || fail "Space expanded argument gst: $abbr_out"
  [[ "$abbr_out" == *"e3=ls && git status "* ]] || fail "Space did not expand gst after &&: $abbr_out"
  [[ "$abbr_out" == *"e4='gst "* ]] || fail "Space expanded inside quote: $abbr_out"
  [[ "$abbr_out" == *"e5=gst "* ]] || fail "Ctrl+Space expanded gst: $abbr_out"
  [[ "$abbr_out" == *"e6=(git status "* ]] || fail "Space did not expand (gst: $abbr_out"
  [[ "$abbr_out" == *"e8=time git status "* ]] || fail "Space did not expand time gst: $abbr_out"
  [[ "$abbr_out" == *"e9=! git status "* ]] || fail "Space did not expand ! gst: $abbr_out"
  [[ "$abbr_out" == *"e10=git gst "* ]] || fail "Space expanded git gst: $abbr_out"

  local dupes
  dupes="$(grep -oE '^[^#=]+' "$HOME/.config/zsh/abbreviations" | sort | uniq -d)"
  [ -z "$dupes" ] || fail "duplicate abbreviation names found: $dupes"
}

# bats test_tags=slow
@test "the tmux OSC hooks are defined only inside tmux" {
  local osc_in
  osc_in="$(TMUX=1 zsh -ic '_tmux_osc_precmd' 2>/dev/null | cat -v)"
  [[ "$osc_in" == *"]133;A"* ]] && [[ "$osc_in" == *"]7;file://"* ]] || fail "missing raw OSC 133/7 inside tmux: $osc_in"
  [[ "$osc_in" != *"Ptmux;"* ]] || fail "unexpected DCS Ptmux wrapper in OSC hook: $osc_in"
  local outside
  # `functions name` exits 1 for an undefined function, so the inner shell exits
  # 1 when the hook is correctly absent; keep that from failing the case.
  outside="$(env -u TMUX zsh -ic 'functions _tmux_osc_precmd >/dev/null 2>&1 && print defined' 2>/dev/null || true)"
  [ -z "$outside" ] || fail "the tmux OSC hook is defined outside tmux"
}

# bats test_tags=slow
@test "zsh refreshes a stale compinit dump on startup" {
  local comp_data="$BATS_TEST_TMPDIR/comp-data"
  mkdir -p "$comp_data/shell"
  : >"$comp_data/shell/zcompdump"
  touch -t 200001010000 "$comp_data/shell/zcompdump"
  local ref_ts="$BATS_TEST_TMPDIR/ref-ts"
  touch -t 202001010000 "$ref_ts"
  AGENT_SANDBOX=1 XDG_DATA_HOME="$comp_data" zsh -ic exit
  [ "$comp_data/shell/zcompdump" -nt "$ref_ts" ] || fail "stale zcompdump was not refreshed"
}

# bats test_tags=slow
@test "Shift+Left returns to the previous directory and the transient prompt restores" {
  local dir_a="$BATS_TEST_TMPDIR/a" dir_b="$BATS_TEST_TMPDIR/a/b"
  mkdir -p "$dir_b"
  local nav_out
  nav_out="$(cd -P "$dir_b" && zsh -ic '
    zle() { :; }
    _zsh_cd_up
    _zsh_cd_back
    print -r -- "here=$PWD"
    cd /tmp
    print -r -- "back=${_dir_hist_back[-1]:-}"
    _zsh_transient_line_finish
    print -r -- "transient=$PROMPT"
    _zsh_transient_precmd
    [[ "$PROMPT" != "%F{magenta}❯%f " ]] && print -r -- "restored=1"
    [[ "${widgets[zle-line-finish]:-}" == "user:azhw:zle-line-finish" ]] && zstyle -L | grep -q "_zsh_transient_line_finish" && print -r -- "hooked=1"
  ' 2>&1)"
  local want_b
  want_b="$(cd "$dir_b" && pwd -P)"
  [[ "$nav_out" == *"here=$want_b"* ]] || fail "Shift+Up then Shift+Left landed wrong: $nav_out"
  [[ "$nav_out" == *"back=$want_b"* ]] || fail "cd /tmp after Shift+Left did not record the previous dir: $nav_out"
  printf '%s\n' "$nav_out" | grep -Fqx 'transient=%F{magenta}❯%f ' || fail "transient prompt did not collapse: $nav_out"
  [[ "$nav_out" == *"restored=1"* ]] || fail "transient precmd did not restore PROMPT: $nav_out"
  [[ "$nav_out" == *"hooked=1"* ]] || fail "transient hook not registered via add-zle-hook-widget: $nav_out"
}

# bats test_tags=slow
@test "ssh-agent startup follows ssh-add's exit status and the saved socket" {
  command -v zsh >/dev/null 2>&1 || skip "zsh not installed"
  local home fake_bin test_path add_log agent_log agent_up saved_env
  home="$(ssh_fixture)"
  fake_bin="$BATS_TEST_TMPDIR/bin"
  add_log="$BATS_TEST_TMPDIR/ssh-add.log"
  agent_log="$BATS_TEST_TMPDIR/ssh-agent.log"
  agent_up="$BATS_TEST_TMPDIR/agent-up"
  saved_env="$home/.local/share/shell/ssh-agent.env"
  test_path="$fake_bin:$PATH:/opt/local/bin:/opt/local/sbin:/opt/local/libexec/gnubin"
  cat >"$fake_bin/ssh-add" <<'SH'
#!/usr/bin/env sh
printf '%s\n' "$*" >>"${FAKE_SSH_ADD_LOG}"
if [ "${1:-}" = "-l" ]; then
  if [ -n "${FAKE_SSH_AGENT_UP:-}" ] && [ -f "${FAKE_SSH_AGENT_UP}" ]; then exit 1; fi
  exit "${FAKE_SSH_ADD_RC:-1}"
fi
exit 0
SH
  cat >"$fake_bin/ssh-agent" <<'SH'
#!/usr/bin/env sh
echo called >>"${FAKE_SSH_AGENT_LOG}"
[ -z "${FAKE_SSH_AGENT_UP:-}" ] || : >"${FAKE_SSH_AGENT_UP}"
printf 'SSH_AUTH_SOCK=/tmp/fake-agent.sock; export SSH_AUTH_SOCK;\n'
SH
  chmod +x "$fake_bin/ssh-add" "$fake_bin/ssh-agent"

  # A case runs one interactive zsh with the fakes and leaves ssh-add's log and
  # ssh-agent's call count for the assertions below.
  ssh_case() {
    : >"$add_log"
    : >"$agent_log"
    run env -u AGENT_SANDBOX -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
      HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_DATA_HOME="$home/.local/share" \
      ZDOTDIR="$home/.config/zsh" MISE_DATA_DIR="$HOME/.local/share/mise" \
      MISE_STATE_DIR="$HOME/.local/state/mise" PATH="$test_path" SSH_AUTH_SOCK="$1" \
      FAKE_OSTYPE="${2:-}" FAKE_SSH_ADD_RC="${3:-1}" FAKE_SSH_ADD_LIST="${4:-}" \
      FAKE_SSH_AGENT_UP="$agent_up" FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
      zsh -ic exit </dev/null
  }

  # Agent up but no key loaded: load the YubiKey and start nothing. Only a
  # non-macOS host keeps the inherited socket; local macOS always replaces it.
  rm -f "$agent_up" "$saved_env"
  : >"$agent_up"
  ssh_case /tmp/existing.sock linux-gnu 1
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when one was already up"
  grep -Fq -- "-q $home/.ssh/id_yk_blue" "$add_log" || fail "expected id_yk_blue added: $(cat "$add_log")"

  # No agent (ssh-add -l exits 2): start one, then load the key.
  rm -f "$agent_up" "$saved_env"
  ssh_case "" darwin24.0 2
  [ "$(wc -l <"$agent_log" | tr -d ' ')" -eq 1 ] || fail "expected ssh-agent once on exit 2: $(cat "$agent_log")"
  grep -Fq -- "-q $home/.ssh/id_yk_blue" "$add_log" || fail "expected id_yk_blue added after the agent started: $(cat "$add_log")"

  # A saved socket whose agent already holds the YubiKey key: nothing to do.
  rm -f "$agent_up"
  printf 'SSH_AUTH_SOCK=/tmp/saved-agent.sock; export SSH_AUTH_SOCK;\n' >"$saved_env"
  ssh_case /tmp/existing.sock darwin24.0 0 "sk-ssh-ed25519@openssh.com AAAA_YK_BLUE_BLOB test"
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when the keys were loaded"
  ! grep -Fq "id_yk_blue" "$add_log" || fail "unexpected key load with the key already present: $(cat "$add_log")"

  # A saved socket holding some other key still gets the missing YubiKey blob.
  ssh_case /tmp/existing.sock darwin24.0 0 "ssh-ed25519 AAAA_OTHER_BLOB user@host"
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when another key was loaded"
  grep -Fq -- "-q $home/.ssh/id_yk_blue" "$add_log" || fail "expected the missing id_yk_blue added: $(cat "$add_log")"

  # A launchd socket on macOS is not the agent-join socket: replace it.
  rm -f "$agent_up" "$saved_env"
  ssh_case "$HOME/.ssh/agent/s.test.local.123" darwin24.0 0
  [ "$(wc -l <"$agent_log" | tr -d ' ')" -eq 1 ] || fail "expected the launchd socket replaced by ssh-agent: $(cat "$agent_log")"

  # Non-macOS keeps a live inherited socket.
  rm -f "$agent_up" "$saved_env"
  ssh_case /tmp/linux-keyring.sock linux-gnu 0 "sk-ssh-ed25519@openssh.com AAAA_YK_BLUE_BLOB test"
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned on non-macOS with a live socket"
}

# bats test_tags=slow
@test "cached shell init is reused, regenerated when its binary changes, and fails silently" {
  command -v zsh >/dev/null 2>&1 || skip "zsh not installed"
  local cache_home="$BATS_TEST_TMPDIR/cache-home" empty_mise="$BATS_TEST_TMPDIR/empty-mise"
  local fake_direnv="$cache_home/.local/bin/direnv" init_dir="$cache_home/.local/share/shell/init"
  mkdir -p "$cache_home/.local/bin" "$cache_home/.local/share/shell" "$empty_mise"
  ln -s "$HOME/.zshenv" "$cache_home/.zshenv"
  ln -s "$HOME/.config" "$cache_home/.config"
  [ ! -f "$HOME/.local/share/shell/zcompdump" ] || cp "$HOME/.local/share/shell/zcompdump" "$cache_home/.local/share/shell/zcompdump"
  cat >"$fake_direnv" <<'SH'
#!/usr/bin/env sh
echo 'export _FAKE_CACHE_V=1'
SH
  chmod +x "$fake_direnv"

  # $1 is the status the direnv hook should print. The binary is only rewritten
  # for a new status: the cache keys on the binary's mtime, so an unchanged
  # startup must leave it untouched for the reuse case below to mean anything.
  cache_case() {
    grep -Fq "_FAKE_CACHE_V=$1'" "$fake_direnv" || {
      cat >"$fake_direnv" <<SH
#!/usr/bin/env sh
echo 'export _FAKE_CACHE_V=$1'
SH
      chmod +x "$fake_direnv"
    }
    run env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
      AGENT_SANDBOX=1 HOME="$cache_home" XDG_CONFIG_HOME="$cache_home/.config" ZDOTDIR="$cache_home/.config/zsh" \
      MISE_DATA_DIR="$empty_mise" MISE_STATE_DIR="$BATS_TEST_TMPDIR/empty-mise-state" \
      PATH="/usr/bin:/bin" zsh -ic 'print -r -- "V=${_FAKE_CACHE_V-unset}"' </dev/null
  }

  cache_case 1
  assert [ -f "$init_dir/direnv.zsh" ]
  # exports.sh sets the carapace env before any cached init, so the header is deterministic.
  [ "$(head -n 1 "$init_dir/direnv.zsh")" = "# cmd: direnv hook zsh bridges:zsh,fish,bash,inshellisense excludes:terragrunt,tofu bin: $fake_direnv" ] \
    || fail "unexpected direnv cache header: $(head -n 1 "$init_dir/direnv.zsh")"
  # mise activate runs uncached on purpose: its output embeds PATH snapshots.
  [ ! -e "$init_dir/mise.zsh" ] || fail "mise init must not be cached: $init_dir/mise.zsh"
  printf '\n# reuse-sentinel\n' >>"$init_dir/direnv.zsh"
  cache_case 1
  grep -q '^# reuse-sentinel$' "$init_dir/direnv.zsh" || fail "the init cache was regenerated on an unchanged startup"

  # A binary newer than the cache regenerates it.
  cache_case 1
  touch -t 202001010000 "$init_dir/direnv.zsh"
  cache_case 2
  grep -q '_FAKE_CACHE_V=2' "$init_dir/direnv.zsh" || fail "the init cache was not regenerated after the binary changed"
  [[ "$output" == *"V=2"* ]] || fail "the shell lost the direnv init: $output"

  # A cache directory the shell cannot write must fall back silently.
  touch -t 202001010000 "$init_dir/direnv.zsh"
  chmod 500 "$init_dir"
  cache_case 3
  chmod 700 "$init_dir"
  [[ "$output" != *"operation not permitted"* ]] || fail "a read-only init cache dir leaked redirect errors: $output"
  [[ "$output" == *"V=3"* ]] || fail "the shell lost direnv init with a read-only cache dir: $output"
}

# bats test_tags=slow
@test "carapace covers former completion tools and preserves terragrunt/tofu wrappers" {
  command -v carapace >/dev/null 2>&1 || skip "carapace not installed"
  local clist tool
  clist="$(carapace --list)"
  for tool in gh kubectl docker mise atuin bat bun fd glow helm k3d lazygit rg uv xh; do
    printf '%s\n' "$clist" | jq -e --arg t "$tool" 'has($t)' >/dev/null || fail "carapace --list missing $tool"
  done
  for tool in chezmoi hf k9s kubecolor kubescape oc rclone sky stern yq; do
    assert [ -f "$HOME/.config/carapace/specs/${tool}.yaml" ]
  done
  for tool in doggo sops topgrade terragrunt tofu; do
    assert [ -f "$HOME/.config/zsh/completions/_${tool}" ]
    zsh -fn "$HOME/.config/zsh/completions/_${tool}"
  done
  if [ -r "$HOME/.config/zsh/.zshrc" ]; then
    local comp_out tg_comp tofu_comp
    comp_out="$(zsh -ic 'printf "%s\t%s" "${_comps[terragrunt]:-}" "${_comps[tofu]:-}"' 2>/dev/null || true)"
    IFS=$'\t' read -r tg_comp tofu_comp <<<"$comp_out"
    [ "$tg_comp" = "_terragrunt" ] || fail "expected terragrunt completion _terragrunt, got: $tg_comp"
    [ "$tofu_comp" = "_tofu" ] || fail "expected tofu completion _tofu, got: $tofu_comp"
  fi
}

# bats test_tags=slow
@test "interactive bash loads shared setup cleanly with zero stderr" {
  local err_out
  # stty here is a third-party init reacting to a non-TTY stdin, not repo output;
  # util-linux quotes the device name on some releases and not on others.
  err_out="$(TERM=vt100 bash -ic true 2>&1 >/dev/null | grep -vE "^bash: (cannot set terminal process group|no job control in this shell)|^stty: '?standard input'?:" || true)"
  [ -z "$err_out" ] || fail "bash -ic true wrote to stderr: $err_out"
  bash -ic 'type cdi >/dev/null && alias ll >/dev/null'
  if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ] && command -v atuin >/dev/null 2>&1; then
    bash -ic 'type __atuin_history >/dev/null'
  fi
}

# bats test_tags=slow
@test "starship config parses and renders 2-line prompt without right prompt or emoji" {
  command -v starship >/dev/null 2>&1 || skip "starship not installed"
  STARSHIP_CONFIG="$HOME/.config/starship.toml" starship print-config >/dev/null
  ! python3 - "$HOME/.config/starship.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
sys.exit(0 if re.search(r"[\U0001F300-\U0001FAFF\u2600-\u276E\u2770-\u27BF]", text) else 1)
PY

  local repo="$BATS_TEST_TMPDIR/starship-repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  # $@ is the prompt's own flags; the config and TERM stay fixed.
  prompt() {
    (cd "$repo" && env -u STARSHIP_SHELL TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt "$@")
  }

  local stripped nl_count
  stripped="$(prompt | perl -pe 's/\e\[[0-9;?]*[ -\/]*[@-~]//g; s/%\{|%\}//g')"
  nl_count="$(printf '%s' "$stripped" | tr -cd '\n' | wc -c | tr -d ' ')"
  [ "$nl_count" -eq 2 ] || fail "expected 2 newlines (3 lines) in prompt, got $nl_count: $stripped"
  [[ "$stripped" == *$'\n❯ ' ]] || fail "expected prompt to end with '❯ ' and no trailing newline: $stripped"

  local right_out
  right_out="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --right)"
  [ -z "$right_out" ] || fail "expected empty right prompt, got: $right_out"

  # The duration module has a 3000ms threshold, and the status symbol only
  # renders on a non-zero exit. The glyph comes from the config so the case
  # cannot silently drift from it.
  local symbol
  symbol="$(awk '/^\[status\]/{s=1;next} s&&/^symbol = "/{sub(/^symbol = "/,"");sub(/ .*/,"");print;exit}' "$HOME/.config/starship.toml")"
  [ -n "$symbol" ] || fail "the starship status section declares no symbol"
  [[ "$(prompt --cmd-duration 4000)" == *"4s"* ]] || fail "expected cmd_duration 4s"
  [[ "$(prompt --cmd-duration 1000)" != *"1s"* ]] || fail "unexpected cmd_duration for 1000ms"
  [[ "$(prompt --status 1)" == *"$symbol 1"* ]] || fail "expected the error status symbol with 1"
  [[ "$(prompt --status 0)" != *"$symbol"* ]] || fail "unexpected error status symbol for status 0"

  local out_on
  out_on="$(AGENT_SANDBOX=1 prompt)"
  [[ "$out_on" == *"sandbox"* ]] || fail "expected the sandbox badge in the prompt: $out_on"
  if [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ] && [ -z "${WSL_DISTRO_NAME:-}" ]; then
    [[ "$(unset AGENT_SANDBOX; prompt)" != *"sandbox"* ]] || fail "unexpected sandbox badge without AGENT_SANDBOX"
    [[ "$(unset AGENT_SANDBOX; WSL_DISTRO_NAME=Ubuntu-24.04 prompt)" == *"wsl"* ]] || fail "expected the wsl badge"
  fi
}

@test "chezmoi data loads cleanly from source" {
  run chezmoi --config "$(render_config)" --source "$REPO_ROOT" data
  [ "$status" -eq 0 ] || fail "chezmoi data failed: $output"
}
