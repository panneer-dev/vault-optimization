#!/usr/bin/env bash
# Option D (comparison model): ONE entity per microservice service account.
#   OPTION_D_METHOD=kubernetes (local Vault): Kubernetes auth at kubernetes/, alias = service-account UID.
#   OPTION_D_METHOD=jwt (Vault outside the cluster cannot call TokenReview): JWT auth at jwt-k8s-svc/,
#     user_claim = service-account UID. Same licence effect: one client per microservice.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
require_vault || exit 1
MOUNT="$OPTION_D_MOUNT"

if [ "$OPTION_D_METHOD" = kubernetes ]; then
  vault auth enable -path="$MOUNT" kubernetes || true
  # Vault runs in-cluster: it uses its own pod's CA and token to call TokenReview.
  vault write "auth/$MOUNT/config" kubernetes_host="https://kubernetes.default.svc"
  while read -r app svc; do
    vault write "auth/$MOUNT/role/$svc" \
      bound_service_account_names="$svc" \
      bound_service_account_namespaces="$app" \
      audience=vault \
      alias_name_source=serviceaccount_uid \
      token_policies="$app-$svc" \
      token_ttl=1h token_max_ttl=4h
  done < "$APPS_FILE"
else
  . "$(dirname "$0")/lib-jwt.sh"
  configure_jwt_mount "$MOUNT"
  while read -r app svc; do
    vault write "auth/$MOUNT/role/$svc" - <<JSON
{
  "role_type": "jwt",
  "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/serviceaccount/uid",
  "user_claim_json_pointer": true,
  "bound_claims": {
    "/kubernetes.io/namespace": "$app",
    "/kubernetes.io/serviceaccount/name": "$svc"
  },
  "claim_mappings": {
    "/kubernetes.io/serviceaccount/name": "service_account_name",
    "/kubernetes.io/namespace": "service_account_namespace"
  },
  "token_policies": ["$app-$svc"],
  "token_ttl": "1h",
  "token_max_ttl": "4h"
}
JSON
  done < "$APPS_FILE"
fi
vault list "auth/$MOUNT/role" || true
