#!/usr/bin/env bash
# The Vault sync pipeline: makes Vault match the inventory. Safe to re-run; run after every change
# to inventory/ (in production: on merge and nightly, as the only writer of this configuration).
#   scripts/10-vault-sync.sh            apply
#   DRY_RUN=1 scripts/10-vault-sync.sh  print the Vault changes instead of making them
#
# On this Vault (prod or non-prod, from inventory/clusters):
#   mounts   prod: jwt-gitops, shared by every prod cluster
#            non-prod: jwt-gitops-<env> per environment, each trusted by every non-prod cluster
#   entity   app-<app>, ONE per app: metadata app, owner, model=gitops
#   aliases  <namespace> on each environment's mount, all on the app's one entity, so every
#            environment and every location is the same client
#   policy   gitops-<location>-<namespace>-<service>: read-only on exactly
#            secret/<org>/<location>/<env>/<app number>/<service>
#   role     <location>-<namespace>-<service> on the environment's mount: user_claim = namespace,
#            bound to that namespace, that service account, and the token issuers of that
#            location's clusters (so a us-west pod can't use a us-east role)
# Then prunes roles and policies that are no longer in Git, disables entities no longer in Git,
# and reports the expected client count (one per app) against what Vault holds.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
require_vault || exit 1
TIER="$(vault_tier)"
Q=/dev/null; [ "${DRY_RUN:-0}" = 1 ] && Q=/dev/stdout
SEED_SECRETS="${SEED_SECRETS:-$([ "$VAULT_MODE" = local ] && echo 1 || echo 0)}"   # lab only: put sample values
WANT="$(mktemp -d)"; trap 'rm -rf "$WANT"' EXIT
: > "$WANT/roles"; : > "$WANT/policies"; : > "$WANT/entities"; : > "$WANT/mounts"
LOCATIONS="$(tier_locations)"
[ -n "$LOCATIONS" ] || { echo "No cluster files for the $TIER Vault in inventory/clusters" >&2; exit 1; }

echo "== KV mount $GITOPS_KV_MOUNT"
vault secrets enable -path="$GITOPS_KV_MOUNT" kv-v2 >"$Q" 2>&1 || true

echo "== Entrances on the $TIER Vault: one JWT mount per environment (prod: one shared)"
# The lab has one cluster, so each mount trusts the keys of the cluster kubectl reaches. With several
# clusters, this step reads every cluster's JWKS from inventory/clusters/*.json and writes the full
# list at once (jwt_validation_pubkeys), and leaves bound_issuer unset: each role binds its own
# location's issuers instead (bound_issuer takes only one value).
for env in $(for f in "$GITOPS_ROOT"/inventory/apps/*.json; do app_envs "$f"; done | sort -u); do
  m="$(env_mount "$env")"; echo "$m" >> "$WANT/mounts"
  configure_jwt_mount "$m" >"$Q"
  echo "  $m"
done

entity_id() { vault read -format=json "identity/entity/name/$1" 2>/dev/null | jq -r '.data.id // empty'; }

for f in "$GITOPS_ROOT"/inventory/apps/*.json; do
  app="$(jq -r .app "$f")"; owner="$(jq -r .owner "$f")"; ent="$(app_entity "$app")"
  echo "$ent" >> "$WANT/entities"
  vault write "identity/entity/name/$ent" metadata=app="$app" metadata=owner="$owner" \
    metadata=model=gitops disabled=false >"$Q"
  EID="$(entity_id "$ent")"; [ -n "$EID" ] || EID="<id-of-$ent>"
  echo "  entity $ent"
  for env in $(app_envs "$f"); do
    ns="$(app_ns "$app" "$env")"; m="$(env_mount "$env")"; ACC="$(mount_accessor "$m")"
    # One alias per mount: the namespace name, linked to the app's one entity.
    if ! vault read -format=json "identity/entity/id/$EID" 2>/dev/null | jq -e --arg a "$ACC" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
      vault write identity/entity-alias name="$ns" canonical_id="$EID" mount_accessor="$ACC" >"$Q"
    fi
    echo "    alias $ns on $m"
    for loc in $LOCATIONS; do
      iss="$(location_issuers "$loc" | jq -R . | jq -sc .)"
      for svc in $(jq -r '.services[].name' "$f"); do
        P="gitops-$loc-$ns-$svc"; R="$(vault_role "$loc" "$ns" "$svc")"; base="$(gitops_kv_path "$loc" "$env" "$f" "$svc")"
        echo "$P" >> "$WANT/policies"; echo "$m/$R" >> "$WANT/roles"
        vault policy write "$P" - >"$Q" <<HCL
path "$GITOPS_KV_MOUNT/data/$base"     { capabilities = ["read"] }
path "$GITOPS_KV_MOUNT/metadata/$base" { capabilities = ["read"] }
HCL
        vault write "auth/$m/role/$R" - >"$Q" <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$ns", "/kubernetes.io/serviceaccount/name": "$svc", "/iss": $iss},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$P"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON
        if [ "$SEED_SECRETS" = 1 ]; then
          vault kv get "$GITOPS_KV_MOUNT/$base" >/dev/null 2>&1 || \
            vault kv put "$GITOPS_KV_MOUNT/$base" DB_USER="${svc//-/_}_$env" DB_PASSWORD="$(openssl rand -hex 12)" \
              LOCATION="$loc" SECRET_VERSION=1 >"$Q"
        fi
        echo "      role $R -> $GITOPS_KV_MOUNT/$base"
      done
    done
  done
done

echo "== Prune what is no longer in Git"
for m in $(sort -u "$WANT/mounts"); do
  for r in $(vault list -format=json "auth/$m/role" 2>/dev/null | jq -r '.[]?'); do
    grep -qx "$m/$r" "$WANT/roles" || { vault delete "auth/$m/role/$r" >"$Q"; echo "  role $m/$r deleted"; }
  done
done
for p in $(vault policy list 2>/dev/null | grep '^gitops-' || true); do
  grep -qx "$p" "$WANT/policies" || { vault policy delete "$p" >"$Q"; echo "  policy $p deleted"; }
done
for e in $(vault list -format=json identity/entity/name 2>/dev/null | jq -r '.[]?' | grep '^app-' || true); do
  grep -qx "$e" "$WANT/entities" && continue
  model="$(vault read -format=json "identity/entity/name/$e" 2>/dev/null | jq -r '.data.metadata.model // empty')"
  [ "$model" = gitops ] || continue           # not ours (the Option E POC's own entities stay)
  vault write "identity/entity/name/$e" disabled=true >"$Q"; echo "  entity $e disabled (kept for audit history)"
done

echo "== Report"
expected="$(sort -u "$WANT/entities" | wc -l | tr -d ' ')"
echo "Locations: $(echo $LOCATIONS). Environments: $(sort -u "$WANT/mounts" | wc -l | tr -d ' ') entrance(s)."
echo "Expected Vault clients for this example: $expected, one per app on the $TIER Vault, whatever the locations and environments."
echo "Roles: $(wc -l < "$WANT/roles" | tr -d ' ') (one per microservice per location and environment); they add no clients."
