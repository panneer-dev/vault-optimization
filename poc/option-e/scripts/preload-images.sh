#!/usr/bin/env bash
# Pulls every image the POC needs on the Mac and imports it into each cluster node with ctr,
# because the node VMs have no internet. Runs automatically from install-cluster.sh (calico, storage, real),
# 01-create-lab.sh (vault, vso) and 02-deploy-apps.sh (apps); run it by hand to pre-stage all.
# Usage: scripts/preload-images.sh [calico|vault|vso|apps|storage|real|csi|db|list|all]...   (default: all = calico storage vault vso apps real)
#   list   print the images without loading them
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
CALICO_VERSION="${CALICO_VERSION:-v3.31.6}"
command -v helm >/dev/null || { echo "helm is needed on the Mac (brew install helm)" >&2; exit 1; }

images_for() {
  case "$1" in
    calico)
      command helm repo add projectcalico "${CALICO_REPO:-https://docs.tigera.io/calico/charts}" >/dev/null 2>&1 || true
      calico_images ;;
    vault)
      [ "$VAULT_MODE" = local ] || return 0          # test-ent / external-ent: Vault is not in the cluster
      command helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
      if [ "$VAULT_EDITION" = ent ]; then chart_images hashicorp/vault "" -f "$ROOT/platform/vault-values-ent.yaml"
      else chart_images hashicorp/vault "" -f "$ROOT/platform/vault-values.yaml"; fi ;;
    vso)
      command helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
      chart_images hashicorp/vault-secrets-operator "" -f "$ROOT/platform/vso-values.yaml" ;;
    apps)
      manifest_images "$ROOT"/apps/*/0[1-9]-*.yaml ;;
    storage)
      manifest_images "$ROOT"/platform/local-storage/local-storage.yaml ;;
    real)
      manifest_images "$ROOT"/apps/real/*/0[1-9]-*.yaml ;;
    csi)
      command helm repo add secrets-store-csi-driver "${CSI_DRIVER_REPO:-https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts}" >/dev/null 2>&1 || true
      command helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
      chart_images secrets-store-csi-driver/secrets-store-csi-driver "" -f "$ROOT/platform/csi/secrets-store-csi-driver-values.yaml"
      chart_images hashicorp/vault "" -f "$ROOT/platform/csi/vault-csi-provider-values.yaml"
      manifest_images "$ROOT"/apps/payments/extras/csi-ledger.yaml.tmpl ;;
    db)
      manifest_images "$ROOT"/apps/db/postgres.yaml "$ROOT"/apps/payments/extras/db-ledger.yaml ;;
    *) echo "unknown image set: $1" >&2; return 1 ;;
  esac
}

LIST_ONLY=false; SETS=()
for a in "${@:-all}"; do
  case "$a" in
    list) LIST_ONLY=true ;;
    all)  SETS+=(calico storage vault vso apps real) ;;
    *)    SETS+=("$a") ;;
  esac
done
[ "${#SETS[@]}" -gt 0 ] || SETS=(calico storage vault vso apps real)

IMAGES="$(for s in ${SETS[@]+"${SETS[@]}"}; do images_for "$s"; done | awk 'NF' | sort -u)"
if [ "$LIST_ONLY" = true ]; then echo "$IMAGES"; exit 0; fi
echo "Loading $(echo "$IMAGES" | wc -l | tr -d ' ') image(s) into the nodes: $(echo $IMAGES)"
preload_images $IMAGES
