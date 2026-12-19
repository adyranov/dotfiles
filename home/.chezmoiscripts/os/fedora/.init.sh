#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "$0")/../.init-common.sh"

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

install_mise
