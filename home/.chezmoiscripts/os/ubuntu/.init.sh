#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "$0")/../.init-common.sh"

if ! command -v curl >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v gpg >/dev/null 2>&1 || ! command -v bash >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1 || ! command -v zsh >/dev/null 2>&1; then
  echo "📦 Installing prerequisites (bash, curl, gnupg, git, unzip, zsh)..."
  sudo apt-get update -qq -o Acquire::Languages=none
  retry sudo apt-get install -y -qq bash curl gnupg git unzip zsh
  echo "  ✅ Prerequisites installed."
fi

if ! locale -a 2>/dev/null | grep -qi 'en_US.utf8'; then
  echo "🌐 Generating en_US.UTF-8 locale..."
  sudo apt-get install -y -qq locales
  echo "en_US.UTF-8 UTF-8" | sudo tee -a /etc/locale.gen >/dev/null
  sudo locale-gen >/dev/null
  echo "  ✅ Locale generated."
fi

install_mise
