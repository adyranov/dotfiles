# shellcheck shell=bash
# Sourced by the DCG hook wrappers next to it; never run directly. Resolves the
# node runtime the guards need — mise's lts install first, then latest, then the
# node on PATH — and leaves $node empty when no candidate is executable, so a
# caller fails closed instead of guessing.
node_dir="${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/node"
node="$node_dir/lts/bin/node"
[ -x "$node" ] || node="$node_dir/latest/bin/node"
[ -x "$node" ] || node="$(command -v node || true)"
