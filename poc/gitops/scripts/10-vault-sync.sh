#!/usr/bin/env bash
# The Vault sync pipeline: makes Vault match the inventory. Safe to re-run; run after every change
# to inventory/ (in production: on merge and nightly, as the only writer of this configuration).
#   scripts/10-vault-sync.sh            apply
#   DRY_RUN=1 scripts/10-vault-sync.sh  print the Vault changes instead of making them
#
# For each app file and each environment it runs in on this Vault:
#   entity  app-<app>-<env> (prod: app-<app>), metadata app, owner, environment, model=gitops
#   alias   <namespace> on the jwt-gitops mount  -> every microservice login of that namespace lands on it
#   policy  gitops-<namespace>-<service>: read-only on each secret path the service lists
#   role    <namespace>-<service>: user_claim = namespace, bound to that namespace AND service account
# Then prunes roles and policies that are no longer in Git, disables entities no longer in Git,
# and reports the expected client count (one per app per environment) against what Vault holds.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
require_vault || exit 1
MOUNT="$GITOPS_MOUNT"; TIER="$(vault_tier)"
Q=/dev/null; [ "${DRY_RUN:-0}" = 1 ] && Q=/dev/stdout
SEED_SECRETS="${SEED_SECRETS:-$([ "$VAULT_MODE" = local ] && echo 1 || echo 0)}"   # lab only: put sample values
WANT="$(mktemp -d)"; trap 'rm -rf "$WANT"' EXIT
: > "$WANT/roles"; : > "$WANT/policies"; : > "$WANT/entities"

echo "== $MOUNT on the $TIER Vault: trusted cluster keys"
# The lab has one cluster, so the keys come from the cluster kubectl reaches. With several clusters,
# this step reads every inventory/clusters/*.json cluster's JWKS and writes the full list at once.
configure_jwt_mount "$MOUNT" >"$Q"
ACC="$(mount_accessor "$MOUNT")"

entity_id() { vault read -format=json "identity/entity/name/$1" 2>/dev/null | jq -r '.data.id // empty'; }

for f in "$GITOPS_ROOT"/inventory/apps/*.json; do
  app="$(jq -r .app "$f")"; owner="$(jq -r .owner "$f")"
  for env in $(app_envs "$f"); do
    ns="$(app_ns "$app" "$env")"; ent="$(app_entity "$app" "$env")"
    echo "$ent" >> "$WANT/entities"
    vault write "identity/entity/name/$ent" metadata=app="$app" metadata=owner="$owner" \
      metadata=environment="$env" metadata=model=gitops disabled=false >"$Q"
    EID="$(entity_id "$ent")"; [ -n "$EID" ] || EID="<id-of-$ent>"
    if ! vault read -format=json "identity/entity/id/$EID" 2>/dev/null | jq -e --arg a "$ACC" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
      vault write identity/entity-alias name="$ns" canonical_id="$EID" mount_accessor="$ACC" >"$Q"
    fi
    echo "  entity $ent <- alias $ns"
    for svc in $(jq -r '.services[].name' "$f"); do
      P="gitops-$ns-$svc"; R="$ns-$svc"
      echo "$P" >> "$WANT/policies"; echo "$R" >> "$WANT/roles"
      paths="$(jq -r --arg s "$svc" '.services[] | select(.name==$s) | .secrets[].path' "$f")"
      {
        for p in $paths; do
          echo "path \"kv/data/$GITOPS_KV_PREFIX/$env/$p\" { capabilities = [\"read\"] }"
          echo "path \"kv/metadata/$GITOPS_KV_PREFIX/$env/$p\" { capabilities = [\"read\"] }"
        done
      } | vault policy write "$P" - >"$Q"
      vault write "auth/$MOUNT/role/$R" - >"$Q" <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$ns", "/kubernetes.io/serviceaccount/name": "$svc"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$P"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON
      if [ "$SEED_SECRETS" = 1 ]; then
        for p in $paths; do
          vault kv get "kv/$GITOPS_KV_PREFIX/$env/$p" >/dev/null 2>&1 || \
            vault kv put "kv/$GITOPS_KV_PREFIX/$env/$p" DB_USER="${svc//-/_}_$env" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1 >"$Q"
        done
      fi
      echo "    role $R -> policy $P ($(echo $paths | wc -w | tr -d ' ') path(s))"
    done
  done
done

echo "== Prune what is no longer in Git"
for r in $(vault list -format=json "auth/$MOUNT/role" 2>/dev/null | jq -r '.[]?'); do
  grep -qx "$r" "$WANT/roles" || { vault delete "auth/$MOUNT/role/$r" >"$Q"; echo "  role $r deleted"; }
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
apps="$(ls "$GITOPS_ROOT"/inventory/apps/*.json | wc -l | tr -d ' ')"
echo "Apps in Git: $apps. Expected Vault clients for this example: $expected (one per app per environment on the $TIER Vault)."
echo "Roles on $MOUNT: $(wc -l < "$WANT/roles" | tr -d ' ') (one per microservice per environment); they add no clients."
