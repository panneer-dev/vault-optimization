#!/usr/bin/env bash
# Option E: ONE JWT mount, ONE entity per application (alias = namespace), ONE role per microservice.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
require_vault || exit 1
MOUNT=jwt-k8s

. "$(dirname "$0")/lib-jwt.sh"
configure_jwt_mount "$MOUNT"
ACCESSOR="$(mount_accessor "$MOUNT")"

# Pre-create one entity per application with a readable name and owner metadata,
# and alias it to the namespace name on this mount. Every microservice login of the
# app then lands on this entity, so Vault counts ONE client per application.
for app in $(cut -d' ' -f1 "$APPS_FILE" | sort -u); do
  if [ "${DRY_RUN:-0}" = 1 ]; then
    vault write identity/entity name="app-$app" metadata=app="$app" metadata=owner="team-$app" metadata=model=option-e
    ENTITY_ID="<id-of-entity-app-$app>"
  else
    ENTITY_ID="$(vault write -format=json identity/entity name="app-$app" \
        metadata=app="$app" metadata=owner="team-$app" metadata=model=option-e | jq -r '.data.id // empty')"
    [[ -n "$ENTITY_ID" ]] || ENTITY_ID="$(vault read -format=json "identity/entity/name/app-$app" | jq -r .data.id)"
  fi
  vault write identity/entity-alias name="$app" canonical_id="$ENTITY_ID" mount_accessor="$ACCESSOR" || true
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
