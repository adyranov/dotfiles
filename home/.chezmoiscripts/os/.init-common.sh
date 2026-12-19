# shellcheck shell=bash
# Sourced by each os/<distro>/.init.sh before its distro-specific steps; never
# run directly. retry() and the mise bootstrap are identical on every distro,
# so they live here once.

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

# install_mise puts ~/.local/bin — where mise.run installs — on PATH and
# installs mise when it is missing.
install_mise() {
  export PATH="${HOME}/.local/bin:${PATH}"
  if ! command -v mise >/dev/null 2>&1; then
    echo "📦 Installing mise..."
    retry sh -c "curl -fsSL https://mise.run/ | GITHUB_TOKEN='${GITHUB_TOKEN:-}' sh"
    echo "  ✅ mise installed."
  fi
}
