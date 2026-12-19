#!/usr/bin/env bash
# Option D (comparison model): Kubernetes auth, ONE entity per microservice service account.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
MOUNT=kubernetes

vault auth enable -path=$MOUNT kubernetes || true
# Vault runs in-cluster: it uses its own pod's CA and token to call TokenReview.
vault write auth/$MOUNT/config kubernetes_host="https://kubernetes.default.svc"

while read -r app svc; do
  vault write auth/$MOUNT/role/$svc \
    bound_service_account_names="$svc" \
    bound_service_account_namespaces="$app" \
    audience=vault \
    alias_name_source=serviceaccount_uid \
    token_policies="$app-$svc" \
    token_ttl=1h token_max_ttl=4h
done < "$APPS_FILE"
vault list auth/$MOUNT/role
