#!/usr/bin/env bash
# Fallback without Argo CD: renders the same chart for every app file with helm and applies it, as
# the ApplicationSet would for this cluster. Use it to try the chart, policy and Vault sync when
# Argo CD's images cannot be loaded. Prunes nothing: run 99-clean.sh to remove.
#   scripts/25-apply-without-argocd.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
R="$GITOPS_ROOT"; TIER="$(vault_tier)"; CLUSTER="$(jq -r .cluster "$(ls "$R"/inventory/clusters/*.json | head -1)")"; LOC="$(lab_location)"
kubectl apply -f "$R/policy/vaultauth-shape.yaml"
preload_images "$DEMO_IMAGE"
for f in "$R"/inventory/apps/*.json; do
  app="$(jq -r .app "$f")"
  echo "== $app on $CLUSTER ($TIER)"
  command helm template "$app" "$R/charts/app-secrets" -f "$f" --set vaultTier="$TIER" --set cluster="$CLUSTER" --set location="$LOC" > "$R/.rendered-$app.yaml"
  # Namespaces first, so the admission policy sees their labels when the VaultAuths arrive.
  kubectl apply -f "$R/.rendered-$app.yaml" --selector gitops.poc/managed=true
  kubectl apply -f "$R/.rendered-$app.yaml"
  rm -f "$R/.rendered-$app.yaml"
done
