#!/usr/bin/env bash
# Resets the in-cluster POC Vault (dev mode keeps everything in memory): restarting vault-0 wipes
# all Vault configuration, secrets, entities and client counts. Run the vault/ scripts again after.
# Only for VAULT_TARGET=local-oss | local-ent; never touches a test or external Vault.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
[ "$VAULT_MODE" = local ] || { echo "VAULT_TARGET=$VAULT_TARGET is not an in-cluster Vault; reset it through its owners" >&2; exit 1; }
kubectl -n vault delete pod vault-0 --wait=true
sleep 5
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=300s
# VSO caches Vault tokens per VaultAuth; tokens from the old Vault are now invalid (403 permission
# denied on reads), so restart VSO to drop its client cache.
kubectl -n vault-secrets-operator-system rollout restart deploy
kubectl -n vault-secrets-operator-system rollout status deploy --timeout=180s
"$ROOT/scripts/forward.sh" vault vault 8200 --stop >/dev/null 2>&1 || true
"$ROOT/scripts/forward.sh" vault vault 8200
echo "Vault reset: empty, client counts at zero. Next: vault/01-base.sh, then vault/02-option-e-jwt.sh (Option E) or vault/03-option-d.sh (Option D)"
