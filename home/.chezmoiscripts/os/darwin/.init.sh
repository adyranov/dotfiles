#!/usr/bin/env bash
set -euo pipefail

ARCH="$(uname -m)"

# shellcheck source=/dev/null
. "$(dirname "$0")/../.init-common.sh"

if ! xcode-select -p >/dev/null 2>&1; then
  echo "🛠️  Installing Xcode Command Line Tools..."
  xcode-select --install
  echo "  ↳ Waiting for installation to complete..."
  until xcode-select -p >/dev/null 2>&1; do sleep 5; done
  echo "  ✅ Xcode Command Line Tools installed."
fi

if ! command -v brew >/dev/null 2>&1; then
  echo "🍺 Installing Homebrew..."
  /bin/sh -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  if [ "${ARCH}" = "arm64" ]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  else
    eval "$(/usr/local/bin/brew shellenv)"
  fi
  echo "  ✅ Homebrew installed."
fi

export PATH="${HOME}/.local/bin:${PATH}"
if [ "${ARCH}" != "arm64" ]; then
  export PATH="/opt/local/bin:/opt/local/sbin:${PATH}"
fi

install_mise
