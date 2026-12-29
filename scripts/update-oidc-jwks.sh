#!/usr/bin/env bash
set -euo pipefail

# Refreshes the public service account signing keys served on GitHub Pages
# (oidc/), used by external OIDC consumers such as Tailscale workload identity
# federation. Run after rotating the k3s service account signing key.
#
# Google doesn't read them from there. It keeps its own copy and refuses tokens
# signed with a new key until that copy is updated too: once the change here is
# published, run google-identity.sh.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

kubectl get --raw /openid/v1/jwks | jq . > "$REPO_ROOT/oidc/openid/v1/jwks.json"
echo "Updated oidc/openid/v1/jwks.json"
echo "Once it is merged and published, run scripts/google-identity.sh to update Google's copy"
