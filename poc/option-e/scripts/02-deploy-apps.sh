#!/usr/bin/env bash
# Deploys both sample apps with the chosen auth model, against the current VAULT_TARGET.
# Usage: scripts/02-deploy-apps.sh option-e   |   scripts/02-deploy-apps.sh option-d
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
MODEL="${1:-option-e}"
AUTH_FILE="auth-$MODEL.yaml"
[ "$MODEL" = option-d ] && [ "$OPTION_D_METHOD" = jwt ] && AUTH_FILE="auth-option-d-jwt.yaml"

# Enterprise namespace targets: VSO logs in to (and reads from) VAULT_NAMESPACE.
with_ns() {
  if [ -n "${VAULT_NAMESPACE:-}" ]; then sed "s|^spec:$|spec:\n  namespace: $VAULT_NAMESPACE|" "$1"; else cat "$1"; fi
}

"$ROOT/scripts/preload-images.sh" apps || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2   # busybox and redis pulled on the Mac, imported into the nodes
relay_start; trap relay_stop EXIT       # safety net for anything missed
for app in payments orders; do
  kubectl apply -f "$ROOT/apps/$app/00-namespace.yaml"
  with_ns "$ROOT/apps/$app/$AUTH_FILE" | kubectl apply -f -
  for f in "$ROOT"/apps/$app/0[1-9]-*.yaml; do kubectl apply -f "$f"; done
done
# VSO logs in again with the new VaultAuth on the next refresh (refreshAfter: 30s); the annotation just nudges a resync.
for app in payments orders; do
  kubectl -n $app annotate vaultstaticsecret --all poc/redeploy="$(date +%s)" --overwrite >/dev/null
done
sleep 45
kubectl get vaultauth,vaultstaticsecret,secret -n payments
kubectl get vaultauth,vaultstaticsecret,secret -n orders
