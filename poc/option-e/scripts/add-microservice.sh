#!/usr/bin/env bash
# Adds a microservice to an existing application, the Option E way, and deploys it.
# Usage: scripts/add-microservice.sh <app> <service>      e.g. scripts/add-microservice.sh payments payments-reports
#
# Where the application mapping lives (nothing per microservice maps it to the app by hand):
#   - The app's identity is its namespace. vault/02-option-e-jwt.sh creates ONE entity per app
#     (app-<app>) with an alias named <app> on the jwt-k8s mount.
#   - Every role on jwt-k8s has user_claim = /kubernetes.io/namespace, so any login from the
#     <app> namespace resolves to alias <app>, so to that app's entity: no new client.
#   - Per microservice there is only: a policy <app>-<service>, a role <service> (bound to the
#     namespace AND the service account, token_policies = <app>-<service>), a KV path, and the
#     ServiceAccount / VaultAuth / VaultStaticSecret / Deployment.
# This script writes those, records the service in apps/apps.txt and the app's manifests, so
# later runs of the vault/ and deploy scripts include it.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
APP="${1:?usage: $0 <app> <service>}"; SVC="${2:?usage: $0 <app> <service>}"
DIR="$ROOT/apps/$APP"
[ -d "$DIR" ] || { echo "Unknown app $APP (no $DIR). A new app also needs its own namespace and entity: add it to apps/apps.txt and re-run vault/02-option-e-jwt.sh" >&2; exit 1; }
require_vault || exit 1

# auth_block FILE NAME: the YAML document in FILE whose metadata.name is NAME (python3: portable, BSD awk lacks multi-char RS).
auth_block() {
  python3 -I -c 'import sys,re
docs=re.split(r"^---[ \t]*$", open(sys.argv[1]).read(), flags=re.M)
print(next((d.strip("\n") for d in docs if re.search(r"^  name: "+re.escape(sys.argv[2])+r"$", d, re.M)), ""))' "$1" "$2"
}

# 1. Files: apps.txt, manifests (copied from the app's first non-vendor service), VaultAuth entries.
TEMPLATE_SVC="$(awk -v a="$APP" '$1==a && $2 !~ /redis$/ {print $2; exit}' "$APPS_FILE")"
TEMPLATE="$(ls "$DIR"/0*-"$TEMPLATE_SVC".yaml)"
if ! grep -qx "$APP $SVC" "$APPS_FILE"; then
  echo "$APP $SVC" >> "$APPS_FILE"
  n=$(( $(ls "$DIR"/0[1-9]-*.yaml | wc -l) + 1 ))
  sed "s/$TEMPLATE_SVC/$SVC/g" "$TEMPLATE" > "$DIR/0$n-$SVC.yaml"
  for f in auth-option-e.yaml auth-option-d.yaml auth-option-d-jwt.yaml; do
    [ -f "$DIR/$f" ] || continue
    { tail -n1 "$DIR/$f" | grep -qx -- '---' || echo "---"; echo; auth_block "$DIR/$f" "$TEMPLATE_SVC" | sed "s/$TEMPLATE_SVC/$SVC/g"; echo "---"; } >> "$DIR/$f"
  done
  echo "Added $APP $SVC to apps/apps.txt, $DIR/0$n-$SVC.yaml and the VaultAuth files"
fi

# 2. Vault: secret, policy, role (same as vault/01-base.sh and vault/02-option-e-jwt.sh, for one service).
KVP="$KV_MOUNT/$(kv_path "$APP" "$SVC")"
if [ "$KV_LEAF" = service ] || ! vault kv get "$KVP" >/dev/null 2>&1; then   # KV_LEAF=app: keep the shared app secret
  vault kv put "$KVP" DB_USER="${SVC//-/_}_user" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1
fi
kv_policy "$APP" "$SVC" | vault policy write "$APP-$SVC" -
vault write "auth/jwt-k8s/role/$SVC" - <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$APP", "/kubernetes.io/serviceaccount/name": "$SVC"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$APP-$SVC"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON

# 3. Kubernetes: the new service only.
render_app "$APP" "$(ls "$DIR"/0*-"$SVC".yaml)" | kubectl apply -f -
auth_block "$DIR/auth-option-e.yaml" "$SVC" | kubectl apply -f -
echo "Waiting for $APP/$SVC-secrets"
for i in $(seq 1 18); do kubectl -n "$APP" get secret "$SVC-secrets" >/dev/null 2>&1 && break; sleep 10; done
kubectl -n "$APP" get vaultstaticsecret "$SVC" && kubectl -n "$APP" get secret "$SVC-secrets"
T="$(kubectl -n "$APP" create token "$SVC" --audience vault --duration 10m)"
echo "Entity for $SVC logins: $(vault write -format=json auth/jwt-k8s/login role="$SVC" jwt="$T" | jq -r .auth.entity_id)"
echo "Entity app-$APP:        $(vault read -format=json "identity/entity/name/app-$APP" | jq -r .data.id)   (same id = no new client)"
