#!/usr/bin/env bash
set -euo pipefail

retry() {
  local attempt=0 max=3 delay=2
  while [ $attempt -lt $max ]; do
    if "$@"; then return 0; fi
    attempt=$((attempt + 1))
    if [ $attempt -lt $max ]; then
      echo "  ↳ Retrying ($attempt/$max) in ${delay}s..." >&2
      sleep $delay
      delay=$((delay * 2))
    fi
  done
  return 1
}

if ! rpm -q dnf5-plugins >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v script >/dev/null 2>&1 || ! command -v chsh >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1 || ! command -v bash >/dev/null 2>&1 || ! command -v zsh >/dev/null 2>&1; then
  echo "📦 Installing prerequisites (bash, curl, dnf5-plugins, git, unzip, util-linux-script, util-linux-user, zsh)..."
  retry sudo dnf5 -y install bash curl dnf5-plugins git unzip util-linux-script util-linux-user zsh
  echo "  ✅ Prerequisites installed."
fi

if ! locale -a 2>/dev/null | grep -qi 'en_US.utf8'; then
  echo "🌐 Installing en_US.UTF-8 locale..."
  retry sudo dnf5 -y install glibc-langpack-en
  echo "  ✅ Locale installed."
fi

export PATH="${HOME}/.local/bin:${PATH}"

if ! command -v mise >/dev/null 2>&1; then
  echo "📦 Installing mise..."
  retry sh -c "curl -fsSL https://mise.run/ | GITHUB_TOKEN='${GITHUB_TOKEN:-}' sh"
  echo "  ✅ mise installed."
fi
