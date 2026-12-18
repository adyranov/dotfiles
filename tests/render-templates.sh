#!/usr/bin/env bash
# Render each template argument with the keyless mock host in a scratch HOME, so
# validation needs neither the operator's config nor the age key.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"' EXIT
sed "s|\${HOME}|${SCRATCH}|g; s|\${SOURCE}|${ROOT_DIR}|g" "${ROOT_DIR}/tests/fixtures/chezmoi-mock.yaml" >"${SCRATCH}/chezmoi.yaml"

rc=0
for f in "$@"; do
  if ! HOME="${SCRATCH}" chezmoi --config "${SCRATCH}/chezmoi.yaml" --source "${ROOT_DIR}" execute-template <"$f" >/dev/null; then
    printf 'failed template %s\n' "$f" >&2
    rc=1
  fi
done
exit "${rc}"
