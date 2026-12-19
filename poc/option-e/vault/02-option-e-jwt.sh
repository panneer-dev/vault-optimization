#!/usr/bin/env bash
# Option E: ONE JWT mount, ONE entity per application (alias = namespace), ONE role per microservice.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
MOUNT=jwt-k8s

vault auth enable -path=$MOUNT jwt || true

# Vault runs in the same cluster, so it can reach the API server's OIDC discovery endpoint.
# For a central Vault outside the cluster use jwt_validation_pubkeys (see doc, TC-12).
CA_PEM="$(kubectl -n vault exec vault-0 -- cat /var/run/secrets/kubernetes.io/serviceaccount/ca.crt)"
ISSUER="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
# The issuer of kubeadm-based clusters (kind, Apple container) is the in-cluster API URL,
# https://kubernetes.default.svc.cluster.local, which Vault can resolve from its pod.
vault write auth/$MOUNT/config \
  oidc_discovery_url="$ISSUER" \
  oidc_discovery_ca_pem="$CA_PEM" \
  bound_issuer="$ISSUER"

ACCESSOR="$(vault auth list -format=json | jq -r ".\"$MOUNT/\".accessor")"

# Pre-create one entity per application with a readable name and owner metadata,
# and alias it to the namespace name on this mount. Every microservice login of the
# app then lands on this entity, so Vault counts ONE client per application.
for app in $(cut -d' ' -f1 "$APPS_FILE" | sort -u); do
  ENTITY_ID="$(vault write -format=json identity/entity name="app-$app" \
      metadata=app="$app" metadata=owner="team-$app" metadata=model=option-e | jq -r '.data.id // empty')"
  [[ -z "$ENTITY_ID" ]] && ENTITY_ID="$(vault read -format=json identity/entity/name/app-$app | jq -r .data.id)"
  vault write identity/entity-alias name="$app" canonical_id="$ENTITY_ID" mount_accessor="$ACCESSOR" >/dev/null || true
  echo "entity app-$app -> $ENTITY_ID (alias '$app' on $MOUNT)"
done

# One role per microservice. user_claim = namespace (the app); bound_claims pin the
# exact namespace AND service account, so a service can only use its own role.
while read -r app svc; do
  vault write auth/$MOUNT/role/$svc - <<JSON
{
  "role_type": "jwt",
  "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace",
  "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {
    "/kubernetes.io/namespace": "$app",
    "/kubernetes.io/serviceaccount/name": "$svc"
  },
  "claim_mappings": {
    "/kubernetes.io/serviceaccount/name": "service_account",
    "/kubernetes.io/namespace": "app_namespace"
  },
  "token_policies": ["$app-$svc"],
  "token_ttl": "1h",
  "token_max_ttl": "4h"
}
JSON
done < "$APPS_FILE"
vault list auth/$MOUNT/role
