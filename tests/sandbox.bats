#!/usr/bin/env bats
# bats file_tags=suite:ai

load 'helper'

# The gh Actions log download redirects to productionresultssa<N>.blob.core.windows.net,
# and N rotates and grows across runs (sa0..sa32 observed), so no exact host list holds.
# The only nono wildcard that matches a rotating account number is the shared
# *.blob.core.windows.net, which the group rule below forbids, and a partial-label
# pattern (productionresultssa*) is rejected at profile load. The orchestrator reads
# CI logs outside the sandbox until the operator rules on the shared namespace.

@test "the shared agent-base profile can read the chezmoi externals cache" {
  # chezmoi in an agent session must never refresh externals over the network:
  # chezmoi's Go build ignores nono's SSL_CERT_FILE, so a fetch of a MITM'd host
  # (github.com) fails x509. The cache the host populates is the only source a
  # session can serve externals from, so the cache directory must be readable
  # inside the sandbox; a miss falls through to the network and fails. Every
  # harness profile extends agent-base, so the shared grant renders there once.
  local out data="$BATS_TEST_TMPDIR/nono-cache-host.json"
  cat >"$data" <<'JSON'
{
  "host": {
    "arch": "arm64",
    "distro": {"family": "darwin", "id": "darwin", "layers": ["darwin", "macports"]},
    "ai_accounts": []
  }
}
JSON
  out="$BATS_TEST_TMPDIR/nono-cache-agent-base.json"
  render_with_data "$REPO_ROOT/home/private_dot_config/nono/exact_profiles/agent-base.json.tmpl" "$out" "$data"
  jq -e --arg home "$HOME" '
    (.filesystem.read // []) | index($home + "/.local/share/chezmoi-cache") != null
  ' "$out" >/dev/null \
    || fail "the agent-base profile cannot read the chezmoi externals cache: a session chezmoi misses the cache, fetches over the network, and fails TLS (chezmoi's Go build ignores SSL_CERT_FILE)"
}

@test "no shared-namespace wildcard enters the egress allowlist" {
  # Group rule in sandbox.toml: a multi-tenant apex never carries a wildcard — any
  # customer can create a matching hostname, which makes it an exfiltration
  # destination. A wildcard under a vendor-controlled service prefix (the ECR and
  # vault shapes already in the file) is a different, accepted case; this guards
  # the bare apex form itself.
  python3 - "$REPO_ROOT/home/.chezmoidata/ai/sandbox.toml" <<'PY'
import sys
import tomllib

shared_apexes = (
    "blob.core.windows.net",
    "core.windows.net",
    "windows.net",
    "amazonaws.com",
    "googleapis.com",
    "cloudfront.net",
    "azurewebsites.net",
    "app.azure.com",
)
banned = {"*." + apex for apex in shared_apexes}

with open(sys.argv[1], "rb") as handle:
    doc = tomllib.load(handle)

sandbox = doc.get("ai", {}).get("sandbox", {})
entries = []
for group in sandbox.get("allow_domain", {}).values():
    entries.extend(group)
for agent in sandbox.get("agents", {}).values():
    entries.extend(agent.get("allow_domain", []))

found = [entry for entry in entries if entry in banned]
if found:
    print(f"shared-namespace wildcard in the allowlist: {found}", file=sys.stderr)
    sys.exit(1)
PY
}
