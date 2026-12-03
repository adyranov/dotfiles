#!/bin/sh
set -e

# An empty download must not reach `sh -c ""`, which succeeds and lets the
# script exec a chezmoi binary that was never written.
fetch_installer() {
  attempt=1
  while [ "$attempt" -le 3 ]; do
    if [ "$(command -v curl)" ]; then
      installer="$(curl -fsLS --retry 3 --retry-all-errors https://get.chezmoi.io)" || installer=""
    elif [ "$(command -v wget)" ]; then
      installer="$(wget -qO- https://get.chezmoi.io)" || installer=""
    else
      echo "❌ Error: curl or wget is required to install chezmoi." >&2
      exit 1
    fi
    if [ -n "$installer" ]; then
      return 0
    fi
    if [ "$attempt" -lt 3 ]; then
      backoff=$((attempt * 2))
      echo "⚠️  Could not download the chezmoi installer, retrying in ${backoff}s..." >&2
      sleep "$backoff"
    fi
    attempt=$((attempt + 1))
  done
  echo "❌ Error: could not download the chezmoi installer from get.chezmoi.io after 3 attempts." >&2
  exit 1
}

main() {
  echo "🚀 Starting dotfiles installation..."

  if [ ! "$(command -v chezmoi)" ]; then
    tmp_dir="$(mktemp -d)"
    chezmoi="$tmp_dir/chezmoi"
    trap 'rm -rf "$tmp_dir"' EXIT
    echo "📦 Downloading chezmoi..."
    fetch_installer
    sh -c "$installer" -- -b "$tmp_dir"
    if [ ! -x "$chezmoi" ]; then
      echo "❌ Error: chezmoi was not installed into $tmp_dir." >&2
      exit 1
    fi
  else
    chezmoi=chezmoi
    echo "✅ chezmoi is already installed."
  fi

  if [ -z "${CI:-}" ] && [ ! -t 0 ] && (exec </dev/tty) 2>/dev/null; then
    exec </dev/tty
  fi

  export PATH="${HOME}/.local/bin:${PATH}"

  if [ -f "$0" ]; then
    # POSIX way to get script's dir
    script_dir="$(cd -P -- "$(dirname -- "$(command -v -- "$0")")" && pwd -P)"
    echo "🔄 Initializing and applying dotfiles from $script_dir..."
    exec "$chezmoi" init --apply "--source=$script_dir" "$@"
  else
    echo "🔄 Initializing and applying dotfiles from GitHub..."
    exec "$chezmoi" init --apply adyranov "$@"
  fi
}

main "$@"
