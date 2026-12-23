#!/usr/bin/env bash
# Installs local storage in the cluster: local-path-provisioner and the storage class "poc-local"
# (platform/local-storage/local-storage.yaml). Its two images are pulled on the Mac and imported into the
# nodes first. Safe to re-run. Called by install-cluster.sh create and scripts/12-real-apps.sh deploy.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/lib/kube-access.sh"
MANIFEST="$ROOT/platform/local-storage/local-storage.yaml"
# shellcheck disable=SC2046
preload_images $(manifest_images "$MANIFEST")
sed "s|image: docker.io/|image: ${IMAGE_REGISTRY:-docker.io}/|" "$MANIFEST" | kubectl apply -f -
kubectl -n poc-local-storage rollout status deploy/local-path-provisioner --timeout=180s
kubectl get storageclass
