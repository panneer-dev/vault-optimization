#!/usr/bin/env bash
# Example: the same 2 applications (payments, orders) in 4 environments (dev, qa, test, perf),
# still reported as 2 Vault clients. The base namespaces (payments, orders) are the dev environment
# (KV_ENV=dev); this script adds qa, test and perf.  Run after the Option E steps (vault/02-option-e-jwt.sh).
#   scripts/09-multi-env.sh          set up, deploy and check
#   scripts/09-multi-env.sh clean    remove the env namespaces, roles, policies, KV paths and mounts
# Optional: ENVS="qa test perf" (default)   SERVICES="payments:payments-api orders:orders-api" (default)
#
# Layout: one namespace per app per environment, <app>-<env> (payments-dev, orders-qa, ...),
# secrets at secret/<org>/<datacenter>/<env>/<app number>/<service>, e.g.
# secret/testorg/us-east/qa/appno1/payments-api (layout and KV_LEAF in vault/00-env.sh).
#
# Why one JWT mount per environment: every Option E role uses user_claim = namespace, so a login
# from payments-dev looks for an alias named "payments-dev". On the single jwt-k8s mount that alias
# cannot be added to app-payments, because an entity holds at most ONE alias per auth mount (it
# already has "payments" there), so Vault would create a new entity per env namespace, which is a
# new client: 2 apps x 3 more envs = 6 more clients. Instead the platform mounts jwt-k8s-<env> (same cluster
# keys) and gives app-payments one alias per mount: payments-dev on jwt-k8s-dev, payments-qa on
# jwt-k8s-qa, ... Every login lands on app-payments, and Vault counts an entity once, whichever
# alias was used: 2 apps x 4 envs = 2 clients.
# The same holds when each environment is its own cluster: each cluster gets its own mount anyway
# (different signing keys), and the app entity gets one alias per cluster mount.
# This only applies within ONE Vault. Separate prod and non-prod Vaults each count their own clients.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
. "$ROOT/vault/lib-jwt.sh"
ENVS="${ENVS:-qa test perf}"
SERVICES="${SERVICES:-payments:payments-api orders:orders-api}"
APPS="$(for s in $SERVICES; do echo "${s%%:*}"; done | sort -u)"

if [ "${1:-}" = clean ]; then
  for env in $ENVS; do
    for app in $APPS; do kubectl delete namespace "$app-$env" --ignore-not-found --wait=false; done
    vault auth disable "jwt-k8s-$env" >/dev/null 2>&1 || true   # also removes the roles and aliases on it
    for s in $SERVICES; do
      app="${s%%:*}"; svc="${s#*:}"
      vault policy delete "$app-$svc-$env" >/dev/null 2>&1 || true
      [ "$env" = "$KV_ENV" ] || vault kv metadata delete "$KV_MOUNT/$(kv_path "$app" "$svc" "$env")" >/dev/null 2>&1 || true   # keep the base env's secret
    done
  done
  for env in $ENVS; do for app in $APPS; do kubectl wait --for=delete "namespace/$app-$env" --timeout=120s >/dev/null 2>&1 || true; done; done
  echo "Multi-environment example removed"; exit 0
fi
[ -z "${1:-}" ] || { echo "Usage: $0 [clean]" >&2; exit 1; }
require_vault || exit 1
Q=/dev/null; [ "${DRY_RUN:-0}" = 1 ] && Q=/dev/stdout   # DRY_RUN: show the Vault changes

# Entities that have an alias on any Option E mount (jwt-k8s or jwt-k8s-<env>): the billable clients of this example.
e_entities() {
  local id
  for id in $(vault list -format=json identity/entity/id 2>/dev/null | jq -r '.[]'); do
    vault read -format=json "identity/entity/id/$id" | jq -r --arg envs "$ENVS" '
      ($envs | split(" ") | map("jwt-k8s-" + . + "/")) as $m |
      select([.data.aliases[]?.mount_path] | any(. as $p | $p == "jwt-k8s/" or ($m | any(. == $p)))) | .data.name'
  done | sort -u
}
monthly() { ( unset VAULT_NAMESPACE; vault read -format=json sys/internal/counters/activity/monthly 2>/dev/null | jq '.data.clients // 0' ) || echo 0; }
before_entities="$(e_entities | wc -l | tr -d ' ')"
before_monthly="$(monthly)"

app_entity() {   # entity id of app-<app>, created by vault/02-option-e-jwt.sh
  local id; id="$(vault read -format=json "identity/entity/name/app-$1" 2>/dev/null | jq -r '.data.id // empty')"
  [ -n "$id" ] || { echo "Entity app-$1 not found: run vault/02-option-e-jwt.sh first" >&2; return 1; }
  echo "$id"
}

echo "== Vault: one JWT mount per environment, one alias per app on each, policy and role per microservice"
for env in $ENVS; do
  MOUNT="jwt-k8s-$env"
  configure_jwt_mount "$MOUNT" >"$Q"
  ACC="$(mount_accessor "$MOUNT")"
  for app in $APPS; do
    EID="$(app_entity "$app")"
    if ! vault read -format=json "identity/entity/id/$EID" | jq -e --arg a "$ACC" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
      vault write identity/entity-alias name="$app-$env" canonical_id="$EID" mount_accessor="$ACC" >"$Q"
    fi
    echo "  $MOUNT: alias $app-$env -> app-$app"
  done
  for s in $SERVICES; do
    app="${s%%:*}"; svc="${s#*:}"; P="$app-$svc-$env"; KP="$KV_MOUNT/$(kv_path "$app" "$svc" "$env")"
    vault kv get "$KP" >/dev/null 2>&1 || \
      vault kv put "$KP" DB_USER="${svc//-/_}_$env" DB_PASSWORD="$(openssl rand -hex 12)" password="redis-$(openssl rand -hex 8)" SECRET_VERSION=1 >"$Q"
    kv_policy "$app" "$svc" "$env" | vault policy write "$P" - >"$Q"
    vault write "auth/$MOUNT/role/$svc" - >"$Q" <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$app-$env", "/kubernetes.io/serviceaccount/name": "$svc"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$P"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON
    echo "  $MOUNT: role $svc -> policy $P ($KP)"
  done
done

echo "== Kubernetes: namespaces <app>-<env>"
"$ROOT/scripts/preload-images.sh" apps >/dev/null 2>&1 || true
render() {   # env app svc
  local env="$1" app="$2" svc="$3" ns="$2-$1"
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels: {app.kubernetes.io/part-of: $app, poc.env: $env}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $svc, namespace: $ns}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: $svc, namespace: $ns, labels: {poc.model: option-e}}
spec:
  method: jwt
  mount: jwt-k8s-$env              # the $env environment's JWT mount
  jwt: {role: $svc, serviceAccount: $svc, audiences: ["vault"], tokenExpirationSeconds: 600}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: {name: $svc, namespace: $ns}
spec:
  vaultAuthRef: $svc
  mount: $KV_MOUNT
  type: kv-v2
  path: $(kv_path "$app" "$svc" "$env")
  refreshAfter: 30s
  hmacSecretData: true
  destination: {name: $svc-secrets, create: true}
  rolloutRestartTargets: [{kind: Deployment, name: $svc}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $svc, namespace: $ns, labels: {app.kubernetes.io/part-of: $app, app.kubernetes.io/name: $svc}}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: $svc}}
  template:
    metadata: {labels: {app.kubernetes.io/part-of: $app, app.kubernetes.io/name: $svc, poc.env: $env}}
    spec:
      serviceAccountName: $svc
      containers:
        - name: app
          image: busybox:1.36
          imagePullPolicy: IfNotPresent
          command: ["sh", "-c", "while true; do echo \"\$(date -u +%FT%TZ) $svc env=$env db_user=\$DB_USER\"; sleep 30; done"]
          envFrom: [{secretRef: {name: $svc-secrets}}]
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
}
for env in $ENVS; do
  for s in $SERVICES; do render "$env" "${s%%:*}" "${s#*:}"; echo "---"; done
done | kubectl apply -f -
echo "waiting for the secrets to sync..."
for i in $(seq 1 24); do
  missing=0
  for env in $ENVS; do for s in $SERVICES; do
    kubectl -n "${s%%:*}-$env" get secret "${s#*:}-secrets" >/dev/null 2>&1 || missing=$((missing+1))
  done; done
  [ "$missing" -eq 0 ] && break
  sleep 10
done

echo "== Checks"
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
for env in $ENVS; do
  for s in $SERVICES; do
    app="${s%%:*}"; svc="${s#*:}"; ns="$app-$env"
    if kubectl -n "$ns" get secret "$svc-secrets" >/dev/null 2>&1; then ok "$ns/$svc-secrets synced from $KV_MOUNT/$(kv_path "$app" "$svc" "$env")"
    else bad "$ns/$svc-secrets missing (kubectl -n $ns describe vaultstaticsecret $svc)"; fi
    EID="$(app_entity "$app")"
    T="$(kubectl -n "$ns" create token "$svc" --audience vault --duration 10m)"
    LE="$(vault write -format=json "auth/jwt-k8s-$env/login" role="$svc" jwt="$T" 2>/dev/null | jq -r '.auth.entity_id // empty')"
    [ "$LE" = "$EID" ] && ok "$svc in $ns lands on app-$app" || bad "$svc in $ns landed on '${LE:-login failed}', not app-$app ($EID)"
  done
done
# Isolation: an environment cannot read another environment's secret, even for the same app and service.
first_env="$(echo "$ENVS" | awk '{print $1}')"; last_env="$(echo "$ENVS" | awk '{print $NF}')"
s1="$(echo "$SERVICES" | awk '{print $1}')"; app="${s1%%:*}"; svc="${s1#*:}"
if [ "$first_env" != "$last_env" ]; then
  T="$(kubectl -n "$app-$first_env" create token "$svc" --audience vault --duration 10m)"
  if vault write -format=json "auth/jwt-k8s-$last_env/login" role="$svc" jwt="$T" >/dev/null 2>&1; then
    bad "$app-$first_env token accepted by the $last_env role"
  else ok "$app-$first_env cannot log in to the $last_env role (namespace bound)"; fi
  VT="$(vault write -format=json "auth/jwt-k8s-$first_env/login" role="$svc" jwt="$T" | jq -r .auth.client_token)"
  LP="$KV_MOUNT/$(kv_path "$app" "$svc" "$last_env")"
  if VAULT_TOKEN="$VT" vault kv get "$LP" >/dev/null 2>&1; then
    bad "$first_env token can read $LP"
  else ok "$first_env token cannot read $LP (policy per env)"; fi
fi

echo
echo "Aliases per application entity (one per mount):"
for app in $APPS; do
  EID="$(app_entity "$app")"
  echo "  app-$app ($EID)"
  vault read -format=json "identity/entity/id/$EID" | jq -r '.data.aliases[] | "      \(.mount_path)  \(.name)"' | sort
done
sleep 5
after_entities="$(e_entities | wc -l | tr -d ' ')"
after_monthly="$(monthly)"
n_apps="$(echo "$APPS" | wc -w | tr -d ' ')"; n_envs="$(echo "$ENVS" | wc -w | tr -d ' ')"
echo
echo "Option E client entities: before $before_entities, after $after_entities (apps: $n_apps, environments: $n_envs)"
[ "$after_entities" = "$before_entities" ] && ok "no new entity for $n_envs environments: still $after_entities Option E client(s)" \
  || bad "Option E client entities $before_entities -> $after_entities"
[ "$before_monthly" = "$after_monthly" ] && ok "activity/monthly clients unchanged ($after_monthly)" \
  || echo "NOTE  activity/monthly clients $before_monthly -> $after_monthly (can lag; re-run scripts/04-license-report.sh in a few minutes)"
echo
echo "Result: $pass passed, $fail failed. Report: scripts/04-license-report.sh (one row per alias, clients counted once per entity)"
[ "$fail" -eq 0 ]
