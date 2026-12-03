#!/usr/bin/env bats
# bats file_tags=suite:config

load 'helper'

@test "XDG base directories and core configs exist" {
  assert_file_exists "$HOME/.config/shell/exports.sh"
  assert_file_exists "$HOME/.config/shell/interactive.sh"
  assert_file_exists "$HOME/.config/starship.toml"
  assert_file_exists "$HOME/.bashrc"
  assert_file_exists "$HOME/.bash_profile"
  assert_file_exists "$HOME/.config/bash/bashrc"
  assert_file_exists "$HOME/.config/git/config"
  assert_file_exists "$HOME/.config/zsh/.zshrc"
  assert_file_exists "$HOME/.config/tmux/tmux.conf"
}

@test "tmux config is framework-free and loads in an isolated server" {
  local conf="$REPO_ROOT/home/private_dot_config/exact_tmux/tmux.conf"
  assert_file_exists "$conf"
  ! grep -rqiE --exclude-dir=.git 'gpakosz|tmux_conf_' "$REPO_ROOT/home" || fail "legacy tmux framework reference under home/"

  command -v tmux >/dev/null 2>&1 || skip "tmux not installed"
  local sock="ceconf-$$-$RANDOM"
  run tmux -L "$sock" -f "$conf" new-session -d
  local load_status="$status" load_output="$output"
  tmux -L "$sock" list-windows >/dev/null 2>&1 || load_status=1
  tmux -L "$sock" kill-server 2>/dev/null || true
  [ "$load_status" -eq 0 ] || fail "tmux rejected $conf: $load_output"
}

@test "Nerd Font installs on desktop hosts only" {
  run chezmoi --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin"]},"interactive":true,"profile":"personal","restricted":false,"type":"desktop"}}' \
    -f "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  [ "$status" -eq 0 ] || fail "desktop Brewfile render failed: $output"
  [[ "$output" == *'cask "font-meslo-lg-nerd-font"'* ]] || fail "desktop host is missing the Nerd Font cask"

  run chezmoi --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"arm64","distro":{"family":"darwin","id":"darwin","layers":["darwin"]},"type":"desktop","interactive":false}}' \
    -f "$REPO_ROOT/home/private_dot_config/exact_brew/Brewfile.tmpl"
  [ "$status" -eq 0 ] || fail "headless Brewfile render failed: $output"
  [[ "$output" != *"font-meslo-lg-nerd-font"* ]] || fail "headless host must not install the Nerd Font"

  # An interactive container is mode=interactive, so the mode axis alone let the
  # font through; R50 forbids it whenever type is ephemeral.
  run chezmoi --source "$REPO_ROOT" execute-template \
    --override-data '{"host":{"arch":"amd64","distro":{"family":"linux","id":"archlinux","layers":["archlinux"]},"interactive":true,"profile":"personal","type":"ephemeral"}}' \
    -f "$REPO_ROOT/home/.chezmoitemplates/os/archlinux/install"
  [ "$status" -eq 0 ] || fail "ephemeral archlinux install render failed: $output"
  [[ "$output" != *"ttf-meslo-nerd"* ]] || fail "ephemeral host must not install the Nerd Font"
}

@test "git config sets expected core defaults" {
  [ "$(git config --file "$HOME/.config/git/config" --includes init.defaultBranch)" = "main" ]
  [ "$(git config --file "$HOME/.config/git/config" --includes pull.rebase)" = "true" ]
  [ "$(git config --file "$HOME/.config/git/config" --includes diff.algorithm)" = "histogram" ]
}

@test "shell exports and zsh configs parse cleanly" {
  sh -n "$HOME/.config/shell/exports.sh"
  sh -n "$HOME/.config/shell/interactive.sh"
  sh -n "$HOME/.config/shell/aliases.sh"
  sh -n "$HOME/.config/shell/functions.sh"
  bash -n "$HOME/.bashrc"
  bash -n "$HOME/.bash_profile"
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
  # These three targets are gated in home/.chezmoiignore.tmpl: _agent on any agent
  # toolchain (base/helpers/any-agent-toolchain), skyl on .toolchains.ai, kubesess
  # on .toolchains.kubernetes. Mirror those conditions; off means not applied.
  local zsh_data ai_enabled kubernetes_enabled any_agent
  zsh_data="$(chezmoi --source "$REPO_ROOT" data)"
  ai_enabled="$(printf '%s' "$zsh_data" | jq -r '.toolchains.ai // false')"
  kubernetes_enabled="$(printf '%s' "$zsh_data" | jq -r '.toolchains.kubernetes // false')"
  any_agent="$(printf '%s' "$zsh_data" | jq -r '[.toolchains.pi, .toolchains.claude] | any')"
  if [ "$any_agent" = "true" ]; then
    assert_file_exists "$HOME/.config/zsh/completions/_agent"
    zsh -fn "$HOME/.config/zsh/completions/_agent"
  fi
  if [ "$ai_enabled" = "true" ]; then
    assert_file_exists "$HOME/.config/shell/functions.d/skyl"
    zsh -fn "$HOME/.config/shell/functions.d/skyl"
  fi
  if [ "$kubernetes_enabled" = "true" ]; then
    assert_file_exists "$HOME/.config/shell/functions.d/kubesess"
    bash -n "$HOME/.config/shell/functions.d/kubesess"
  fi
}

@test "zsh config has no legacy framework references, loads plugins offline, and sets keybindings" {
  ! grep -rqiE --exclude-dir=plugins --exclude='*.zwc' 'z4h|zsh4humans|p10k|ohmyzsh' "$HOME/.config/zsh" || fail "legacy framework reference found under ~/.config/zsh"
  local err_out
  err_out="$(TERM=vt100 zsh -ic exit 2>&1 >/dev/null || true)"
  [ -z "$err_out" ] || fail "zsh -ic exit wrote to stderr: $err_out"

  # Sequence-specific: stock emacs also binds M-b/M-f, so only the exact
  # reported sequence lines prove our (lowercase) bindings are in place.
  local has_abbr=0 expected_count=0
  if [ -r "$HOME/.config/zsh/conf.d/60-abbr.zsh" ]; then
    has_abbr=1
    expected_count="$(grep -cE '^[^#=]+=' "$REPO_ROOT/home/private_dot_config/exact_zsh/private_abbreviations")"
  fi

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
    print -r -- "md=$(alias md)"
    print -r -- "d_fn=$(whence -w d)"
    print -r -- "ml=$(zstyle -L ":completion:*" matcher-list)"
    print -r -- "ft=$(zstyle -L ":fzf-tab:*" fzf-flags)"
    BUFFER="ls -la"; CURSOR=0; _zsh_sudo_command_line; print -r -- "sudo_on=$BUFFER:$CURSOR"
    CURSOR=0; _zsh_sudo_command_line; print -r -- "sudo_off=$BUFFER:$CURSOR"
    _clip_buf=""; _clip_rc=0
    _clipcopy() { _clip_buf="$(cat)"; return "$_clip_rc"; }
    copypath /; print -r -- "cp_root=$_clip_buf:$?"
    _clip_rc=7; copypath .; print -r -- "cp_fail=$?"
    if [[ -r "$HOME/.config/zsh/conf.d/60-abbr.zsh" ]]; then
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
      LBUFFER="echo \$(gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e7=$LBUFFER"
      LBUFFER="time gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e8=$LBUFFER"
      LBUFFER="! gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e9=$LBUFFER"
      LBUFFER="git gst"; RBUFFER=""; _abbr_expand_space; print -r -- "e10=$LBUFFER"
    fi
    functions _tmux_osc_precmd >/dev/null 2>&1 && print -r -- "osc_out=defined" || print -r -- "osc_out=absent"
  ')"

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
  [[ -n "$wc_val" && "$wc_val" != *[./-]* ]] \
    || fail "WORDCHARS should exclude /, -, .: $wc_val"
  [[ "$shell_cfg_out" == *"opts=on:on:on:on"* ]] || fail "missing directory options: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"dots=../.."* ]] || fail "missing ... global alias: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"md=md='mkdir -p'"* ]] || fail "missing md alias: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"d_fn=d: function"* ]] || fail "missing d function: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"ml=zstyle ':completion:*' matcher-list"* ]] || fail "missing completion matcher-list: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"ft=zstyle ':fzf-tab:*' fzf-flags"* ]] || fail "missing fzf-tab fzf-flags: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"sudo_on=sudo ls -la:5"* ]] || fail "sudo toggle on failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"sudo_off=ls -la:0"* ]] || fail "sudo toggle off at col 0 failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"cp_root=/:0"* ]] || fail "copypath / failed: $shell_cfg_out"
  [[ "$shell_cfg_out" == *"cp_fail=7"* ]] || fail "copypath did not preserve _clipcopy exit status: $shell_cfg_out"

  local promoted_path
  promoted_path="$(PATH="/usr/bin:/bin:$HOME/.local/bin" zsh -ic 'print -r -- "$PATH"' </dev/null)"
  [[ ":$promoted_path:" == *":$HOME/.local/bin:"*":/usr/bin:"* ]] || fail "expected ~/.local/bin promoted ahead of /usr/bin: $promoted_path"

  if [ "$has_abbr" -eq 1 ]; then
    local dupes
    [[ "$shell_cfg_out" == *"count=$expected_count"* ]] || fail "expected $expected_count abbreviations: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"gst=git status"* ]] || fail "expected gst -> git status: $shell_cfg_out"
    [[ "$shell_cfg_out" == *'czs=cd $(chezmoi source-path)'* ]] || fail "expected czs -> cd \$(chezmoi source-path): $shell_cfg_out"
    [[ "$shell_cfg_out" == *'drm!=docker container rm -f'* ]] || fail "expected drm! -> docker container rm -f: $shell_cfg_out"
    [[ "$shell_cfg_out" == *'kge=kubectl get events --sort-by=".lastTimestamp"'* ]] || fail "expected kge value containing = to load intact: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"x=ouch decompress"* ]] || fail "expected x -> ouch decompress: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"legacy=0"* ]] || fail "orphaned encode64 abbreviations still present: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e1=git status "* ]] || fail "Space did not expand gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e2=echo gst "* ]] || fail "Space expanded argument gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e3=ls && git status "* ]] || fail "Space did not expand gst after &&: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e4='gst "* ]] || fail "Space expanded inside quote: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e5=gst "* ]] || fail "Ctrl+Space expanded gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e6=(git status "* ]] || fail "Space did not expand (gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *'e7=echo $(git status '* ]] || fail "Space did not expand echo \$(gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e8=time git status "* ]] || fail "Space did not expand time gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e9=! git status "* ]] || fail "Space did not expand ! gst: $shell_cfg_out"
    [[ "$shell_cfg_out" == *"e10=git gst "* ]] || fail "Space expanded git gst: $shell_cfg_out"
    dupes="$(grep -oE '^[^#=]+' "$HOME/.config/zsh/abbreviations" | sort | uniq -d)"
    [ -z "$dupes" ] || fail "duplicate abbreviation names found: $dupes"
  fi

  local osc_in
  osc_in="$(TMUX=1 zsh -ic '_tmux_osc_precmd' 2>/dev/null | cat -v)"
  [[ "$osc_in" == *"]133;A"* ]] && [[ "$osc_in" == *"]7;file://"* ]] || fail "missing raw OSC 133/7 inside tmux: $osc_in"
  [[ "$osc_in" != *"Ptmux;"* ]] || fail "unexpected DCS Ptmux wrapper in OSC hook: $osc_in"
  [[ "$shell_cfg_out" == *"osc_out=absent"* ]] || fail "tmux OSC hook should not be defined outside tmux"
}

@test "carapace covers former completion tools and preserves terragrunt/tofu wrappers" {
  command -v carapace >/dev/null 2>&1 || skip "carapace not installed"
  local clist tool
  clist="$(carapace --list)"
  for tool in gh kubectl docker mise atuin bat bun fd glow helm k3d lazygit rg uv xh; do
    printf '%s\n' "$clist" | jq -e --arg t "$tool" 'has($t)' >/dev/null || fail "carapace --list missing $tool"
  done
  for tool in chezmoi hf k9s kubecolor kubescape oc rclone sky stern yq; do
    assert_file_exists "$HOME/.config/carapace/specs/${tool}.yaml"
  done
  for tool in doggo sops topgrade terragrunt tofu; do
    assert_file_exists "$HOME/.config/zsh/completions/_${tool}"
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

@test "interactive bash loads shared setup cleanly with zero stderr" {
  local err_out
  err_out="$(TERM=vt100 bash -ic true 2>&1 >/dev/null | grep -vE "^bash: (cannot set terminal process group|no job control in this shell)|^stty: 'standard input'" || true)"
  [ -z "$err_out" ] || fail "bash -ic true wrote to stderr: $err_out"
  bash -ic 'type cdi >/dev/null && alias ll >/dev/null'
  if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ] && command -v atuin >/dev/null 2>&1; then
    bash -ic 'type __atuin_history >/dev/null'
  fi
}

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

  local out_repo stripped nl_count right_out dur_4s dur_1s st_1 st_0
  out_repo="$(cd "$repo" && env -u AGENT_SANDBOX -u STARSHIP_SHELL TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt)"
  stripped="$(printf '%s' "$out_repo" | perl -pe 's/\e\[[0-9;?]*[ -\/]*[@-~]//g; s/%\{|%\}//g')"
  nl_count="$(printf '%s' "$stripped" | tr -cd '\n' | wc -c | tr -d ' ')"
  [ "$nl_count" -eq 2 ] || fail "expected 2 newlines (3 lines) in prompt, got $nl_count: $stripped"
  [[ "$stripped" == *$'\n❯ ' ]] || fail "expected prompt to end with '❯ ' and no trailing newline: $stripped"

  right_out="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --right)"
  [ -z "$right_out" ] || fail "expected empty right prompt, got: $right_out"

  dur_4s="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --cmd-duration 4000)"
  [[ "$dur_4s" == *"4s"* ]] || fail "expected cmd_duration 4s on line 1: $dur_4s"
  dur_1s="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --cmd-duration 1000)"
  [[ "$dur_1s" != *"1s"* ]] || fail "unexpected cmd_duration for 1000ms (<3000ms): $dur_1s"

  st_1="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --status 1)"
  [[ "$st_1" == *" 1"* ]] || fail "expected error status symbol+1 in prompt: $st_1"
  st_0="$(cd "$repo" && TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt --status 0)"
  [[ "$st_0" != *""* ]] || fail "unexpected error status symbol for status 0: $st_0"

  local out_on out_off out_wsl
  out_on="$(TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" AGENT_SANDBOX=1 starship prompt)"
  [[ "$out_on" == *"sandbox"* ]] || fail "expected sandbox badge in prompt: $out_on"
  if [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ] && [ -z "${WSL_DISTRO_NAME:-}" ]; then
    out_off="$(env -u AGENT_SANDBOX TERM=xterm-256color STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt)"
    [[ "$out_off" != *"sandbox"* ]] || fail "unexpected sandbox badge when AGENT_SANDBOX is unset: $out_off"
    out_wsl="$(env -u AGENT_SANDBOX TERM=xterm-256color WSL_DISTRO_NAME=Ubuntu-24.04 STARSHIP_CONFIG="$HOME/.config/starship.toml" starship prompt)"
    # container badge may legitimately co-exist when CI runs in a container-ish env
    [[ "$out_wsl" == *"wsl"* ]] || fail "expected wsl badge: $out_wsl"
  fi
}

@test "zsh refreshes stale compinit dump, tracks Shift+arrow dir history, caches init, and handles ssh-agent" {
  # 1. Stale zcompdump (>24h) is refreshed on startup
  local comp_data="$BATS_TEST_TMPDIR/comp-data"
  mkdir -p "$comp_data/shell"
  : >"$comp_data/shell/zcompdump"
  touch -t 200001010000 "$comp_data/shell/zcompdump"
  local ref_ts="$BATS_TEST_TMPDIR/ref-ts"
  touch -t 202001010000 "$ref_ts"
  AGENT_SANDBOX=1 XDG_DATA_HOME="$comp_data" zsh -ic exit
  [ "$comp_data/shell/zcompdump" -nt "$ref_ts" ] || fail "stale zcompdump was not refreshed"

  # 2. Shift+Up -> Shift+Left returns, Shift+Left -> cd /tmp records previous dir, and transient prompt toggles
  local dir_a="$BATS_TEST_TMPDIR/a" dir_b="$BATS_TEST_TMPDIR/a/b"
  mkdir -p "$dir_b"
  local nav_out
  nav_out="$(cd -P "$dir_b" && zsh -ic '
    zle() { :; }
    _zsh_cd_up
    _zsh_cd_back
    print -r -- "$PWD"
    cd /tmp
    print -r -- "${_dir_hist_back[-1]:-}"
    _zsh_transient_line_finish
    print -r -- "$PROMPT"
    _zsh_transient_precmd
    [[ "$PROMPT" != "%F{magenta}❯%f " ]] && print -r -- "restored"
    [[ "${widgets[zle-line-finish]:-}" == "user:azhw:zle-line-finish" ]] && zstyle -L | grep -q "_zsh_transient_line_finish" && print -r -- "hooked"
  ')"
  local line1 line2 line3 line4 line5
  line1="$(printf '%s\n' "$nav_out" | sed -n '1p')"
  line2="$(printf '%s\n' "$nav_out" | sed -n '2p')"
  line3="$(printf '%s\n' "$nav_out" | sed -n '3p')"
  line4="$(printf '%s\n' "$nav_out" | sed -n '4p')"
  line5="$(printf '%s\n' "$nav_out" | sed -n '5p')"
  [ "$line1" = "$(cd "$dir_b" && pwd -P)" ] || fail "Shift+Up then Shift+Left landed in $line1"
  [ "$line2" = "$(cd "$dir_b" && pwd -P)" ] || fail "cd /tmp after Shift+Left did not record previous dir: $line2"
  [ "$line3" = "%F{magenta}❯%f " ] || fail "transient prompt did not collapse: $line3"
  [ "$line4" = "restored" ] || fail "transient precmd did not restore PROMPT: $line4"
  [ "$line5" = "hooked" ] || fail "transient hook not registered via add-zle-hook-widget: $line5"

  # 3. Real zsh -ic ssh-agent + YubiKey loading across exit codes 1, 2, and 0
  local fake_bin="$BATS_TEST_TMPDIR/fake-bin"
  local ssh_home="$BATS_TEST_TMPDIR/ssh-home"
  local add_log="$BATS_TEST_TMPDIR/ssh-add.log"
  local agent_log="$BATS_TEST_TMPDIR/ssh-agent.log"
  local agent_up="$BATS_TEST_TMPDIR/agent-up"
  mkdir -p "$fake_bin" "$ssh_home/.ssh" "$ssh_home/.local/share/shell"
  # zsh reads ${ZDOTDIR:-$HOME}/.zshenv, so a shim must live inside ZDOTDIR
  # itself: build a real zsh dir whose entries link to the real config, then
  # drop a generated .zshenv that sources the real exports and re-prepends
  # fake_bin. brew shellenv (inside the real zshenv) prepends
  # /opt/homebrew/bin, which on runners shadows the fakes otherwise.
  mkdir -p "$ssh_home/.config/zsh"
  local f b
  for f in "$HOME/.config/zsh"/* "$HOME/.config/zsh"/.[!.]*; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    [ "$b" = ".zshenv" ] && continue
    ln -s "$f" "$ssh_home/.config/zsh/$b"
  done
  for f in "$HOME/.config"/* "$HOME/.config"/.[!.]*; do
    [ -e "$f" ] || continue
    b="$(basename "$f")"
    [ "$b" = "zsh" ] && continue
    ln -s "$f" "$ssh_home/.config/$b"
  done
  cat >"$ssh_home/.config/zsh/.zshenv" <<SH
. "$HOME/.config/zsh/.zshenv"
export ZDOTDIR="$ssh_home/.config/zsh"
export FAKE_ZSHENV_SHIM=1
[ -n "\${FAKE_OSTYPE:-}" ] && OSTYPE="\$FAKE_OSTYPE"
path=("$fake_bin" \$path)
hash -r
# Functions, not just PATH shims: interactive init may reorder PATH (brew
# shellenv), but a defined function always wins over the external.
ssh-add() {
  printf '%s\n' "\$*" >>"\$FAKE_SSH_ADD_LOG"
  case "\${1:-}" in
    -l|-L)
      if [ -n "\${FAKE_SSH_AGENT_UP:-}" ] && [ -f "\${FAKE_SSH_AGENT_UP}" ]; then
        return 1
      fi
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
  [ ! -f "$HOME/.local/share/shell/zcompdump" ] || cp "$HOME/.local/share/shell/zcompdump" "$ssh_home/.local/share/shell/zcompdump"
  : >"$ssh_home/.ssh/id_yk_blue"
  cat >"$fake_bin/ssh-add" <<'SH'
#!/usr/bin/env sh
printf '%s\n' "$*" >>"${FAKE_SSH_ADD_LOG}"
if [ "${1:-}" = "-l" ]; then
  if [ -n "${FAKE_SSH_AGENT_UP:-}" ] && [ -f "${FAKE_SSH_AGENT_UP}" ]; then
    exit 1
  fi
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
  local test_path="$fake_bin:$PATH:/opt/local/bin:/opt/local/sbin:/opt/local/libexec/gnubin"
  # Case 1: forwarded SSH_CONNECTION with ssh-add -l exiting 1 (agent up, no keys) -> 0 ssh-agent calls, key added.
  # Also assert the fake ssh functions won over $path after zsh init.
  : >"$add_log"
  : >"$agent_log"
  rm -f "$ssh_home/.local/share/shell/ssh-agent.env"
  local resolve
  resolve="$(env -u AGENT_SANDBOX -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" SSH_CONNECTION=1 SSH_AUTH_SOCK=/tmp/existing.sock \
    FAKE_SSH_ADD_RC=1 FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic 'print -r -- "$(whence -w ssh-add)" "$(whence -w ssh-agent)"' </dev/null)"
  case "$resolve" in
    "ssh-add: function ssh-agent: function"*) ;;
    *) fail "fake ssh functions not defined after zsh init: $resolve" ;;
  esac
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when ssh-add exited 1"
  grep -Fq -- "-q $ssh_home/.ssh/id_yk_blue" "$add_log" || fail "expected id_yk_blue added on exit 1: $(cat "$add_log")"

  # Case 2: ssh-add -l exits 2 (no agent) -> 1 ssh-agent call, then key added
  : >"$add_log"
  : >"$agent_log"
  rm -f "$agent_up" "$ssh_home/.local/share/shell/ssh-agent.env"
  env -u AGENT_SANDBOX -u SSH_AUTH_SOCK -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" \
    FAKE_SSH_ADD_RC=2 FAKE_SSH_AGENT_UP="$agent_up" FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic exit </dev/null
  [ "$(wc -l <"$agent_log" | tr -d ' ')" -eq 1 ] || fail "expected ssh-agent once on exit 2, got: $(wc -l <"$agent_log")"
  grep -Fq -- "-q $ssh_home/.ssh/id_yk_blue" "$add_log" || fail "expected id_yk_blue added after agent start: $(cat "$add_log")"

  # Case 3: saved ssh-agent.env with ssh-add -l exiting 0 (keys loaded) -> 0 ssh-agent calls, no key add
  : >"$add_log"
  : >"$agent_log"
  printf 'SSH_AUTH_SOCK=/tmp/saved-agent.sock; export SSH_AUTH_SOCK;\n' >"$ssh_home/.local/share/shell/ssh-agent.env"
  env -u AGENT_SANDBOX -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" SSH_AUTH_SOCK=/tmp/existing.sock \
    FAKE_SSH_ADD_RC=0 FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic exit </dev/null
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when ssh-add exited 0"
  ! grep -Fq -- "id_yk_blue" "$add_log" || fail "unexpected ssh-add key load when keys already loaded: $(cat "$add_log")"

  # Case 4: local macOS launchd socket (~/.ssh/agent/s.*.local.*) is ignored -> spawns ssh-agent and adds id_yk_blue
  : >"$add_log"
  : >"$agent_log"
  rm -f "$agent_up" "$ssh_home/.local/share/shell/ssh-agent.env"
  env -u AGENT_SANDBOX -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" SSH_AUTH_SOCK="$HOME/.ssh/agent/s.test.local.123" FAKE_OSTYPE=darwin24.0 \
    FAKE_SSH_ADD_RC=0 FAKE_SSH_AGENT_UP="$agent_up" FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic exit </dev/null
  [ "$(wc -l <"$agent_log" | tr -d ' ')" -eq 1 ] || fail "expected launchd socket to be replaced by ssh-agent, got: $(wc -l <"$agent_log")"
  grep -Fq -- "-q $ssh_home/.ssh/id_yk_blue" "$add_log" || fail "expected id_yk_blue added after replacing launchd socket: $(cat "$add_log")"

  # Case 5: saved ssh-agent.env with ssh-add -L exiting 0 with another key -> missing YubiKey .pub blob is still added
  : >"$add_log"
  : >"$agent_log"
  printf 'SSH_AUTH_SOCK=/tmp/saved-agent.sock; export SSH_AUTH_SOCK;\n' >"$ssh_home/.local/share/shell/ssh-agent.env"
  printf 'sk-ssh-ed25519@openssh.com AAAA_YK_BLUE_BLOB test\n' >"$ssh_home/.ssh/id_yk_blue.pub"
  env -u AGENT_SANDBOX -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" SSH_AUTH_SOCK=/tmp/existing.sock \
    FAKE_SSH_ADD_RC=0 FAKE_SSH_ADD_LIST="ssh-ed25519 AAAA_OTHER_BLOB user@host" \
    FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic exit </dev/null
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned when existing agent had another key"
  grep -Fq -- "-q $ssh_home/.ssh/id_yk_blue" "$add_log" || fail "expected missing id_yk_blue to be added when another key is loaded: $(cat "$add_log")"

  # Case 6: non-macOS keeps live inherited SSH_AUTH_SOCK even without SSH_CONNECTION
  : >"$add_log"
  : >"$agent_log"
  rm -f "$ssh_home/.local/share/shell/ssh-agent.env"
  env -u AGENT_SANDBOX -u SSH_CONNECTION -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    PATH="$test_path" SSH_AUTH_SOCK=/tmp/linux-keyring.sock FAKE_OSTYPE=linux-gnu \
    FAKE_SSH_ADD_RC=0 FAKE_SSH_ADD_LIST="sk-ssh-ed25519@openssh.com AAAA_YK_BLUE_BLOB test" \
    FAKE_SSH_ADD_LOG="$add_log" FAKE_SSH_AGENT_LOG="$agent_log" \
    zsh -ic exit </dev/null
  [ ! -s "$agent_log" ] || fail "ssh-agent spawned on non-macOS with live inherited SSH_AUTH_SOCK"

  # 4. Tool init cache reuses existing file and regenerates when key changes
  local starship_cache="$ssh_home/.local/share/shell/init/starship.zsh"
  local mise_cache="$ssh_home/.local/share/shell/init/mise.zsh"
  assert_file_exists "$starship_cache"
  # Bridges/excludes are exported by exports.sh before any cached init, so they must
  # appear in the header even when the first shell starts without them in the env.
  grep -q '^# cmd: starship init zsh bridges:zsh,fish,bash,inshellisense excludes:terragrunt,tofu bin: ' "$starship_cache" \
    || fail "starship cache header lacks carapace env: $(head -n 1 "$starship_cache")"
  # mise activate runs uncached on purpose: its output embeds PATH snapshots,
  # so no ~/.local/share/shell/init/mise.zsh may ever be written.
  [ ! -e "$mise_cache" ] || fail "mise init must not be cached: $mise_cache"
  printf '\n# reuse-sentinel\n' >>"$starship_cache"
  local mise_whence
  mise_whence="$(env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    AGENT_SANDBOX=1 HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    zsh -ic 'typeset -f _mise_hook >/dev/null; whence -w mise' </dev/null)"
  [ "$mise_whence" = "mise: function" ] || fail "mise activation did not define a function: $mise_whence"
  grep -q '^# reuse-sentinel$' "$starship_cache" || fail "starship init cache was unexpectedly regenerated on second startup"
  [ ! -e "$mise_cache" ] || fail "mise init cache appeared on second startup: $mise_cache"
  printf '# cmd: stale init zsh bridges: excludes: bin: /stale/starship\n' >"$starship_cache"
  env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    AGENT_SANDBOX=1 HOME="$ssh_home" XDG_CONFIG_HOME="$ssh_home/.config" XDG_DATA_HOME="$ssh_home/.local/share" ZDOTDIR="$ssh_home/.config/zsh" \
    MISE_DATA_DIR="$HOME/.local/share/mise" MISE_STATE_DIR="$HOME/.local/state/mise" \
    zsh -ic exit </dev/null
  grep -Eq '^# cmd: starship init zsh bridges:.* excludes:.* bin: .*/starship$' "$starship_cache" || fail "stale init cache header was not regenerated: $(head -n 1 "$starship_cache")"

  local fake_cache_home="$BATS_TEST_TMPDIR/fake-cache-home" empty_mise="$BATS_TEST_TMPDIR/empty-mise"
  local fake_direnv="$fake_cache_home/.local/bin/direnv"
  mkdir -p "$fake_cache_home/.local/bin" "$fake_cache_home/.local/share/shell" "$empty_mise"
  ln -s "$HOME/.zshenv" "$fake_cache_home/.zshenv"
  ln -s "$HOME/.config" "$fake_cache_home/.config"
  [ ! -f "$HOME/.local/share/shell/zcompdump" ] || cp "$HOME/.local/share/shell/zcompdump" "$fake_cache_home/.local/share/shell/zcompdump"
  cat >"$fake_direnv" <<'SH'
#!/usr/bin/env sh
echo 'export _FAKE_CACHE_V=1'
SH
  chmod +x "$fake_direnv"
  local direnv_cache="$fake_cache_home/.local/share/shell/init/direnv.zsh"
  env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    AGENT_SANDBOX=1 HOME="$fake_cache_home" XDG_CONFIG_HOME="$fake_cache_home/.config" ZDOTDIR="$fake_cache_home/.config/zsh" \
    MISE_DATA_DIR="$empty_mise" MISE_STATE_DIR="$BATS_TEST_TMPDIR/empty-mise-state" \
    PATH="/usr/bin:/bin" zsh -ic exit </dev/null
  assert_file_exists "$direnv_cache"
  local head1
  head1="$(head -n 1 "$direnv_cache")"
  # exports.sh sets the carapace env before any cached init, so the header is fully deterministic.
  [[ "$head1" == "# cmd: direnv hook zsh bridges:zsh,fish,bash,inshellisense excludes:terragrunt,tofu bin: $fake_direnv" ]] \
    || fail "unexpected direnv cache header: $head1"
  grep -q '_FAKE_CACHE_V=1' "$direnv_cache" || fail "expected v1 in direnv cache"
  touch -t 202001010000 "$direnv_cache"
  cat >"$fake_direnv" <<'SH'
#!/usr/bin/env sh
echo 'export _FAKE_CACHE_V=2'
SH
  chmod +x "$fake_direnv"
  env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    AGENT_SANDBOX=1 HOME="$fake_cache_home" XDG_CONFIG_HOME="$fake_cache_home/.config" ZDOTDIR="$fake_cache_home/.config/zsh" \
    MISE_DATA_DIR="$empty_mise" MISE_STATE_DIR="$BATS_TEST_TMPDIR/empty-mise-state" \
    PATH="/usr/bin:/bin" zsh -ic exit </dev/null
  grep -q '_FAKE_CACHE_V=2' "$direnv_cache" || fail "init cache was not regenerated after touching binary newer than cache"

  # 5. A denied init cache dir must fall back silently (no redirect errors in zsh).
  touch -t 202001010000 "$direnv_cache"
  cat >"$fake_direnv" <<'SH'
#!/usr/bin/env sh
echo 'export _FAKE_CACHE_V=3'
SH
  chmod 500 "${direnv_cache%/*}"
  local ro_err
  ro_err="$(env -u __MISE_DIFF -u __MISE_ORIG_PATH -u __MISE_SESSION \
    AGENT_SANDBOX=1 HOME="$fake_cache_home" XDG_CONFIG_HOME="$fake_cache_home/.config" ZDOTDIR="$fake_cache_home/.config/zsh" \
    MISE_DATA_DIR="$empty_mise" MISE_STATE_DIR="$BATS_TEST_TMPDIR/empty-mise-state" \
    PATH="/usr/bin:/bin" zsh -ic 'print -r -- "VDIR=${_FAKE_CACHE_V-unset}"' 2>&1 </dev/null)"
  chmod 700 "${direnv_cache%/*}"
  [[ "$ro_err" == *"operation not permitted"* ]] && fail "read-only init cache dir leaked redirect errors: $ro_err"
  [[ "$ro_err" == *"VDIR=3"* ]] || fail "shell lost direnv init with read-only cache dir: $ro_err"
}

@test "chezmoi data loads cleanly from source" {
  run chezmoi --source "$REPO_ROOT" data
  [ "$status" -eq 0 ] || fail "chezmoi data failed: $output"
}
