#!/usr/bin/env bash
# Removes the whole lab. Vault dev mode is in-memory, so all POC data goes with it.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CLUSTER_NAME="${CLUSTER_NAME:-vso-poc}"
"$ROOT/scripts/forward.sh" vault vault 8200 --stop >/dev/null 2>&1 || true
case "${RUNTIME:-apple}" in
  apple) "$ROOT/platform/apple-container/install-cluster.sh" delete ;;
  kind)  kind delete cluster --name "$CLUSTER_NAME" ;;
esac
