#!/usr/bin/env bash
# Automated checks for TC-02 .. TC-07. Prints PASS/FAIL per check.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
MOUNT="${MOUNT:-jwt-k8s}"   # Option D: MOUNT=$OPTION_D_MOUNT (kubernetes or jwt-k8s-svc)
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
tok() { kubectl -n "$1" create token "$2" --audience vault --duration 10m; }
login() { vault write -field=token "auth/$MOUNT/login" role="$1" jwt="$2" 2>/dev/null; }

echo "== TC-02 every microservice has its own synced Secret"
while read -r app svc; do
  if kubectl -n "$app" get secret "$svc-secrets" >/dev/null 2>&1; then ok "$app/$svc-secrets exists"; else bad "$app/$svc-secrets missing"; fi
done < "$APPS_FILE"

echo "== TC-03 a service cannot use a sibling's role (same app)"
T="$(tok payments payments-fraud)"
if login payments-ledger "$T" >/dev/null; then bad "payments-fraud logged in as payments-ledger"; else ok "payments-fraud denied role payments-ledger"; fi

echo "== TC-03b a service token cannot read a sibling's path"
FT="$(login payments-fraud "$T")"
LP="$KV_MOUNT/$(kv_path payments payments-ledger)"; FP="$KV_MOUNT/$(kv_path payments payments-fraud)"
if [ "$KV_LEAF" = service ]; then
  if VAULT_TOKEN="$FT" vault kv get "$LP" >/dev/null 2>&1; then bad "fraud read ledger secret"; else ok "fraud denied $LP"; fi
else
  echo "SKIP  KV_LEAF=app: the services of payments share $LP, so a sibling can read it"
fi
if VAULT_TOKEN="$FT" vault kv get "$FP" >/dev/null 2>&1; then ok "fraud reads its own path $FP"; else bad "fraud cannot read own path"; fi
OP="$KV_MOUNT/$(kv_path orders orders-api)"
if VAULT_TOKEN="$FT" vault kv get "$OP" >/dev/null 2>&1; then bad "payments-fraud read $OP"; else ok "payments-fraud denied another app's path $OP"; fi

echo "== TC-04 cross-application isolation"
OT="$(tok orders orders-api)"
if login payments-api "$OT" >/dev/null; then bad "orders-api logged in as payments-api"; else ok "orders-api denied role payments-api"; fi

echo "== TC-04b one entity per app (Option E only)"
if [[ "$MOUNT" == "jwt-k8s" ]]; then
  E1="$(vault write -format=json auth/$MOUNT/login role=payments-api jwt="$(tok payments payments-api)" | jq -r .auth.entity_id)"
  E2="$(vault write -format=json auth/$MOUNT/login role=payments-ledger jwt="$(tok payments payments-ledger)" | jq -r .auth.entity_id)"
  E3="$(vault write -format=json auth/$MOUNT/login role=orders-api jwt="$OT" | jq -r .auth.entity_id)"
  [[ "$E1" == "$E2" ]] && ok "payments-api and payments-ledger share entity $E1" || bad "payments services got different entities"
  [[ "$E1" != "$E3" ]] && ok "orders has its own entity $E3" || bad "orders shares payments entity"
fi

echo "== TC-05 rotation reaches the pod"
vault kv patch "$KV_MOUNT/$(kv_path payments payments-api)" SECRET_VERSION=2 >/dev/null
sleep 45
V="$(kubectl -n payments get secret payments-api-secrets -o jsonpath='{.data.SECRET_VERSION}' | base64 -d)"
[[ "$V" == "2" ]] && ok "payments-api-secrets SECRET_VERSION=2" || bad "Secret still at version $V"
kubectl -n payments rollout status deploy/payments-api --timeout=90s >/dev/null && ok "payments-api restarted by rolloutRestartTargets"

echo "== TC-06 vendor product (Redis) authenticates with the synced password"
PW="$(kubectl -n orders get secret orders-redis-secrets -o jsonpath='{.data.password}' | base64 -d)"
POD="$(kubectl -n orders get pod -l app.kubernetes.io/name=orders-redis -o jsonpath='{.items[0].metadata.name}')"
R="$(kubectl -n orders exec "$POD" -- redis-cli -a "$PW" --no-auth-warning PING 2>/dev/null)"
[[ "$R" == "PONG" ]] && ok "redis PING with Vault-sourced password" || bad "redis auth failed ($R)"

echo
echo "Result: $pass passed, $fail failed"
