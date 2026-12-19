#!/usr/bin/env bash
# Deploys both sample apps with the chosen auth model.
# Usage: scripts/02-deploy-apps.sh option-e   |   scripts/02-deploy-apps.sh option-d
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODEL="${1:-option-e}"
for app in payments orders; do
  kubectl apply -f "$ROOT/apps/$app/00-namespace.yaml"
  kubectl apply -f "$ROOT/apps/$app/auth-$MODEL.yaml"
  for f in "$ROOT"/apps/$app/0[1-9]-*.yaml; do kubectl apply -f "$f"; done
done
# VSO logs in again with the new VaultAuth on the next refresh (refreshAfter: 30s); the annotation just nudges a resync.
for app in payments orders; do
  kubectl -n $app annotate vaultstaticsecret --all poc/redeploy="$(date +%s)" --overwrite >/dev/null
done
sleep 20
kubectl get vaultauth,vaultstaticsecret,secret -n payments
kubectl get vaultauth,vaultstaticsecret,secret -n orders
