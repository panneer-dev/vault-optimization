#!/usr/bin/env bash
# Deploys both sample apps with the chosen auth model, against the current VAULT_TARGET.
# Usage: scripts/02-deploy-apps.sh option-e | option-d | clean
#   clean: delete the payments, orders, db and payments-batch namespaces (apps, VaultAuths, synced Secrets, extras).
#          Vault configuration is kept.
# Switching models needs no separate clean-up: the previous model's Secrets, VaultStaticSecrets and
# the scale-test extra are removed first, then the script waits until every Secret is re-synced.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
MODEL="${1:-option-e}"
case "$MODEL" in
  clean)
    for ns in payments orders db payments-batch; do kubectl delete namespace "$ns" --ignore-not-found --wait=true; done
    echo "Apps removed (Vault configuration kept)."; exit 0 ;;
  option-e|option-d) ;;
  *) echo "Usage: $0 option-e | option-d | clean" >&2; exit 1 ;;
esac
require_vault || exit 1
AUTH_FILE="auth-$MODEL.yaml"
[ "$MODEL" = option-d ] && [ "$OPTION_D_METHOD" = jwt ] && AUTH_FILE="auth-option-d-jwt.yaml"

# Enterprise namespace targets: VSO logs in to (and reads from) VAULT_NAMESPACE.
with_ns() {
  if [ -n "${VAULT_NAMESPACE:-}" ]; then sed "s|^spec:$|spec:\n  namespace: $VAULT_NAMESPACE|" "$1"; else cat "$1"; fi
}

"$ROOT/scripts/preload-images.sh" apps || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2   # busybox and redis pulled on the Mac, imported into the nodes
relay_start; trap relay_stop EXIT       # safety net for anything missed
# Clean switch between models: remove the previous model's synced Secrets and the scale-test
# extra (payments-reports), so every Secret below is synced fresh with the new VaultAuth.
for app in payments orders; do
  if kubectl get namespace "$app" >/dev/null 2>&1; then
    kubectl -n "$app" delete deploy,serviceaccount,vaultauth,vaultstaticsecret -l app.kubernetes.io/name=payments-reports --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n "$app" delete deploy,serviceaccount,vaultauth,vaultstaticsecret payments-reports --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n "$app" delete vaultstaticsecret --all --ignore-not-found --wait=true >/dev/null
    kubectl -n "$app" delete secret -l app.kubernetes.io/managed-by=hashicorp-vso --ignore-not-found --wait=true >/dev/null
  fi
done
while read -r app svc; do   # by name too, in case a Secret lost its VSO label
  kubectl -n "$app" delete secret "$svc-secrets" --ignore-not-found >/dev/null 2>&1 || true
done < "$APPS_FILE"
kubectl -n payments delete secret payments-reports-secrets --ignore-not-found >/dev/null 2>&1 || true
for app in payments orders; do
  kubectl apply -f "$ROOT/apps/$app/00-namespace.yaml"
  with_ns "$ROOT/apps/$app/$AUTH_FILE" | kubectl apply -f -
  for f in "$ROOT"/apps/$app/0[1-9]-*.yaml; do render_app "$app" "$f" | kubectl apply -f -; done
done

echo "Waiting for VSO to sync every Secret with the $MODEL VaultAuth (up to 3 minutes)"
missing=""
for i in $(seq 1 18); do
  missing=""
  while read -r app svc; do
    kubectl -n "$app" get secret "$svc-secrets" >/dev/null 2>&1 || missing="$missing $app/$svc"
  done < "$APPS_FILE"
  [ -z "$missing" ] && break
  sleep 10
done
kubectl get vaultauth,vaultstaticsecret,secret -n payments
kubectl get vaultauth,vaultstaticsecret,secret -n orders
kubectl get vaultauth -A -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,METHOD:.spec.method,MOUNT:.spec.mount
if [ -n "$missing" ]; then
  echo "!! Not synced:$missing" >&2
  for m in $missing; do
    echo "--- ${m%%/*}/${m#*/}: last events" >&2
    kubectl -n "${m%%/*}" describe vaultstaticsecret "${m#*/}" | tail -8 >&2
  done
  # Probe the first unsynced service the way VSO does: log in with its role, list the token's
  # policies, read its KV path, and show the policy. This tells a missing policy, a role without
  # token_policies and a stale VSO token apart.
  m="${missing# }"; m="${m%% *}"; papp="${m%%/*}"; psvc="${m#*/}"
  pmount=jwt-k8s; [ "$MODEL" = option-d ] && pmount="$OPTION_D_MOUNT"
  echo "--- probe: $papp/$psvc via auth/$pmount" >&2
  ptok_jwt="$(kubectl -n "$papp" create token "$psvc" --audience vault --duration 10m)"
  plogin="$(vault write -format=json "auth/$pmount/login" role="$psvc" jwt="$ptok_jwt" 2>&1)" || true
  echo "token policies: $(echo "$plogin" | jq -c '.auth.policies' 2>/dev/null || echo "$plogin" | tail -n 3)" >&2
  ptok="$(echo "$plogin" | jq -r '.auth.client_token // empty' 2>/dev/null)"
  if [ -n "$ptok" ]; then
    ppath="$KV_MOUNT/$(kv_path "$papp" "$psvc")"
    if VAULT_TOKEN="$ptok" vault kv get "$ppath" >/dev/null 2>&1; then
      echo "direct read of $ppath with a fresh token: OK -> VSO holds a stale token; run: kubectl -n vault-secrets-operator-system rollout restart deploy" >&2
    else
      echo "direct read of $ppath with a fresh token: DENIED -> policy problem; re-run vault/01-base.sh" >&2
    fi
  fi
  echo "policy $papp-$psvc:" >&2; vault policy read "$papp-$psvc" >&2 || echo "  (missing: re-run vault/01-base.sh)" >&2
  exit 1
fi
echo "All Secrets synced with $MODEL"
