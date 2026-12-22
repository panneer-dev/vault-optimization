#!/usr/bin/env bash
# TC-07: scaling replicas and adding a NEW microservice must not add a client under Option E.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
before="$(vault read -format=json sys/internal/counters/activity/monthly | jq '.data.clients')"

kubectl -n payments scale deploy/payments-api --replicas=5

# New microservice payments-reports: policy, role, secret, manifests (same pattern as the others).
vault kv put "$KV_MOUNT/$(kv_path payments payments-reports)" DB_USER=payments_reports_user DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1
kv_policy payments payments-reports | vault policy write payments-payments-reports -
vault write auth/jwt-k8s/role/payments-reports - <<JSON
{"role_type":"jwt","bound_audiences":["vault"],"user_claim":"/kubernetes.io/namespace","user_claim_json_pointer":true,
 "bound_claims":{"/kubernetes.io/namespace":"payments","/kubernetes.io/serviceaccount/name":"payments-reports"},
 "claim_mappings":{"/kubernetes.io/serviceaccount/name":"service_account","/kubernetes.io/namespace":"app_namespace"},
 "token_policies":["payments-payments-reports"],"token_ttl":"1h"}
JSON
sed 's/payments-notifier/payments-reports/g' "$ROOT/apps/payments/04-payments-notifier.yaml" > "${TMPDIR:-/tmp}/04-payments-reports.yaml"
render_app payments "${TMPDIR:-/tmp}/04-payments-reports.yaml" | kubectl apply -f -
cat <<YAML | kubectl apply -f -
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: payments-reports, namespace: payments}
spec:
  method: jwt
  mount: jwt-k8s
  jwt: {role: payments-reports, serviceAccount: payments-reports, audiences: ["vault"]}
YAML
sleep 60
after="$(vault read -format=json sys/internal/counters/activity/monthly | jq '.data.clients')"
echo "clients before=$before after=$after (expected: equal)"
kubectl -n payments get secret payments-reports-secrets >/dev/null && echo "payments-reports synced"
