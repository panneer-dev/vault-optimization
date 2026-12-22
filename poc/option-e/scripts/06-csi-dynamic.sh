#!/usr/bin/env bash
# Optional extras on top of Option E (run after scripts/02-deploy-apps.sh option-e):
#   1. Secrets Store CSI driver + Vault CSI provider: payments-ledger-csi mounts its secrets as files
#      (no Kubernetes Secret). Works with every VAULT_TARGET; the provider logs in on jwt-k8s.
#   2. PostgreSQL + database secrets engine: dynamic users and a rotating static password for
#      payments-ledger, via VSO VaultDynamicSecret and via the CSI mount. Local Vault targets only
#      (a Vault outside the laptop cannot reach the laptop's Postgres); DB_DEMO=off skips it.
# Charts and images come through the Mac like everything else (no egress from the nodes).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
DB_DEMO="${DB_DEMO:-auto}"
[ "$DB_DEMO" = auto ] && { [ "$VAULT_MODE" = local ] && DB_DEMO=on || DB_DEMO=off; }
CSI_DRIVER_REPO="${CSI_DRIVER_REPO:-https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts}"

sets="csi"; [ "$DB_DEMO" = on ] && sets="csi db"
"$ROOT/scripts/preload-images.sh" $sets || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2
relay_start; trap relay_stop EXIT

echo "== Secrets Store CSI driver and Vault CSI provider"
helm repo add secrets-store-csi-driver "$CSI_DRIVER_REPO" >/dev/null 2>&1 || true
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update secrets-store-csi-driver hashicorp >/dev/null
helm upgrade --install csi secrets-store-csi-driver/secrets-store-csi-driver -n kube-system \
  -f "$ROOT/platform/csi/secrets-store-csi-driver-values.yaml" --wait --timeout 5m
helm upgrade --install vault-csi hashicorp/vault -n vault-csi --create-namespace \
  -f "$ROOT/platform/csi/vault-csi-provider-values.yaml" --wait --timeout 5m

if [ "$DB_DEMO" = on ]; then
  echo "== PostgreSQL and the database secrets engine"
  kubectl apply -f "$ROOT/apps/db/postgres.yaml"
  kubectl -n db rollout status deploy/postgres --timeout=180s
  kubectl -n db wait --for=condition=Ready pod -l app.kubernetes.io/name=postgres --timeout=120s
  "$ROOT/vault/04-database.sh"
fi

echo "== payments-ledger extras"
export VAULT_ADDR_IN_CLUSTER
VAULT_NAMESPACE_LINE=""; [ -n "${VAULT_NAMESPACE:-}" ] && VAULT_NAMESPACE_LINE="    vaultNamespace: \"$VAULT_NAMESPACE\""
STATIC_DB_OBJECT=""
if [ "$DB_DEMO" = on ]; then
  STATIC_DB_OBJECT='      - objectName: STATIC_DB_PASSWORD
        secretPath: database/static-creds/payments-ledger-static
        secretKey: password'
fi
export VAULT_NAMESPACE_LINE STATIC_DB_OBJECT
export LEDGER_KV_DATA_PATH="$KV_MOUNT/data/$(kv_path payments payments-ledger)"
perl -pe 's/\$\{(\w+)\}/exists $ENV{$1} ? $ENV{$1} : $&/ge' "$ROOT/apps/payments/extras/csi-ledger.yaml.tmpl" | kubectl apply -f -
[ "$DB_DEMO" = on ] && kubectl apply -f "$ROOT/apps/payments/extras/db-ledger.yaml"

kubectl -n payments rollout status deploy/payments-ledger-csi --timeout=180s
[ "$DB_DEMO" = on ] && kubectl -n payments rollout status deploy/payments-ledger-db --timeout=180s
kubectl -n payments exec deploy/payments-ledger-csi -- ls -l /mnt/secrets
[ "$DB_DEMO" = on ] && kubectl -n payments get vaultdynamicsecret
echo "Next: scripts/07-csi-dynamic-tests.sh"
