#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "$0")/../.init-common.sh"

if ! pacman -Qi bash >/dev/null 2>&1 || ! pacman -Qi git >/dev/null 2>&1 || ! pacman -Qi curl >/dev/null 2>&1 || ! pacman -Qi unzip >/dev/null 2>&1 || ! pacman -Qi zsh >/dev/null 2>&1; then
  echo "📦 Installing prerequisites (bash, curl, git, unzip, zsh)..."
  retry sudo pacman -Syu --noconfirm bash curl git unzip zsh
  echo "  ✅ Prerequisites installed."
fi

if ! locale -a 2>/dev/null | grep -qi 'en_US.utf8'; then
  echo "🌐 Generating en_US.UTF-8 locale..."
  sudo sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
  sudo locale-gen
  echo "  ✅ Locale generated."
fi

install_mise
