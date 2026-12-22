#!/usr/bin/env bash
# Example: a new payments microservice in ANOTHER namespace that still counts as the payments client.
#   scripts/08-cross-namespace.sh          set up, deploy and check (run after the Option E steps)
#   scripts/08-cross-namespace.sh clean    remove the namespace, role, alias and mount
#
# Why a second mount: on jwt-k8s every role uses user_claim = namespace, so a login from namespace
# payments-batch would look for alias "payments-batch" and, finding none, Vault would create a NEW
# entity, which is a new client. The alias cannot simply be added to app-payments on jwt-k8s,
# because an entity holds at most one alias per auth mount (it already has "payments" there).
# So the platform mounts a second JWT auth, jwt-k8s-xns (same cluster keys), and gives app-payments
# a second alias there named "payments-batch". Logins via that mount land on app-payments.
# Vault: an entity's aliases "count as the same entity, regardless of the authentication method".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
. "$ROOT/vault/lib-jwt.sh"
APP=payments; NS=payments-batch; SVC=payments-settlement; MOUNT2=jwt-k8s-xns
MANIFEST="$ROOT/apps/cross-namespace/payments-settlement.yaml"

if [ "${1:-}" = clean ]; then
  kubectl delete namespace "$NS" --ignore-not-found --wait=true
  vault delete "auth/$MOUNT2/role/$SVC" >/dev/null 2>&1 || true
  vault auth disable "$MOUNT2" >/dev/null 2>&1 || true   # also removes the alias on this mount
  vault policy delete "$APP-$SVC" >/dev/null 2>&1 || true
  vault kv metadata delete "$KV_MOUNT/$(kv_path "$APP" "$SVC")" >/dev/null 2>&1 || true
  echo "Cross-namespace example removed"; exit 0
fi
require_vault || exit 1
clients() { vault read -format=json sys/internal/counters/activity/monthly 2>/dev/null | jq '.data.clients // 0'; }
before="$(clients)"
EID="$(vault read -format=json "identity/entity/name/app-$APP" | jq -r .data.id)"
[ -n "$EID" ] && [ "$EID" != null ] || { echo "Entity app-$APP not found: run vault/02-option-e-jwt.sh first" >&2; exit 1; }

echo "== Vault: second mount $MOUNT2, alias $NS -> app-$APP, policy and role for $SVC"
configure_jwt_mount "$MOUNT2"
ACC2="$(mount_accessor "$MOUNT2")"
if ! vault read -format=json "identity/entity/id/$EID" | jq -e --arg a "$ACC2" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
  vault write identity/entity-alias name="$NS" canonical_id="$EID" mount_accessor="$ACC2" >/dev/null
fi
# Same layout as the app's other services: secret/testorg/us-east/dev/appno1/payments-settlement
vault kv put "$KV_MOUNT/$(kv_path "$APP" "$SVC")" DB_USER="${SVC//-/_}_user" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1 >/dev/null
kv_policy "$APP" "$SVC" | vault policy write "$APP-$SVC" -
vault write "auth/$MOUNT2/role/$SVC" - <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$NS", "/kubernetes.io/serviceaccount/name": "$SVC"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$APP-$SVC"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON

echo "== Kubernetes: namespace $NS with $SVC"
"$ROOT/scripts/preload-images.sh" apps >/dev/null 2>&1 || true
render_app "$APP" "$MANIFEST" | kubectl apply -f -
for i in $(seq 1 18); do kubectl -n "$NS" get secret "$SVC-secrets" >/dev/null 2>&1 && break; sleep 10; done
kubectl -n "$NS" get vaultauth,vaultstaticsecret,secret

echo "== Checks"
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
kubectl -n "$NS" get secret "$SVC-secrets" >/dev/null 2>&1 && ok "$NS/$SVC-secrets synced" || bad "$NS/$SVC-secrets missing"
T="$(kubectl -n "$NS" create token "$SVC" --audience vault --duration 10m)"
LE="$(vault write -format=json "auth/$MOUNT2/login" role="$SVC" jwt="$T" | jq -r .auth.entity_id)"
[ "$LE" = "$EID" ] && ok "$SVC login (namespace $NS) lands on app-$APP ($EID)" || bad "$SVC login landed on $LE, not app-$APP ($EID)"
T2="$(kubectl -n payments create token payments-api --audience vault --duration 10m)"
LE2="$(vault write -format=json auth/jwt-k8s/login role=payments-api jwt="$T2" | jq -r .auth.entity_id)"
[ "$LE2" = "$EID" ] && ok "payments-api (namespace payments) is the same entity" || bad "payments-api landed on $LE2"
if vault write -format=json auth/jwt-k8s/login role=payments-api jwt="$T" >/dev/null 2>&1; then bad "$SVC token accepted by a payments role"; else ok "$SVC cannot use payments-api's role (namespace and service account bound)"; fi
echo "aliases of app-$APP:"
vault read -format=json "identity/entity/id/$EID" | jq -r '.data.aliases[] | "  \(.mount_path)  \(.name)"'
sleep 5
after="$(clients)"
[ "$before" = "$after" ] && ok "monthly clients unchanged ($after)" || bad "monthly clients $before -> $after"
echo
echo "Result: $pass passed, $fail failed"
