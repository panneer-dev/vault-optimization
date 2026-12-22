#!/usr/bin/env bash
# Base Vault setup: audit log, client counting, KV v2, seed secrets, per-microservice policies.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
require_vault || exit 1

# 1. Audit log (gives per-microservice usage under Option E). File lives inside the vault-0 pod.
vault audit enable file file_path=/tmp/vault-audit.log || true

# 2. Client counting. Enabled by default on Enterprise; explicit here so the POC also works on Community.
vault write sys/internal/counters/config enabled=enable retention_months=48

# 3. KV v2 at $KV_MOUNT/ (dev-mode Vault already has secret/), layout
#    <org>/<datacenter>/<environment>/<application number>[/<service>]  (see vault/00-env.sh)
vault secrets enable -path="$KV_MOUNT" kv-v2 2>/dev/null || true
echo "KV layout: $KV_MOUNT/$(kv_path '<app>' '<service>' | sed "s|$(app_no '<app>')|<app number>|") (KV_LEAF=$KV_LEAF)"

# Seed one secret per path. With KV_LEAF=app the app's services share it, so it also carries the
# "password" key the vendor product (orders-redis) needs.
seeded=" "
while read -r app svc; do
  p="$(kv_path "$app" "$svc")"
  case "$seeded" in *" $p "*) continue ;; esac
  seeded="$seeded$p "
  if [ "$KV_LEAF" = service ] && [[ "$svc" == *redis ]]; then
    vault kv put "$KV_MOUNT/$p" password="redis-$(openssl rand -hex 8)" SECRET_VERSION=1
  elif [ "$KV_LEAF" = service ]; then
    vault kv put "$KV_MOUNT/$p" DB_USER="${svc//-/_}_user" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1
  else
    vault kv put "$KV_MOUNT/$p" DB_USER="${app}_user" DB_PASSWORD="$(openssl rand -hex 12)" \
      password="redis-$(openssl rand -hex 8)" SECRET_VERSION=1
  fi
done < "$APPS_FILE"

# One policy per microservice (its role's token_policies), reading only its own path above.
# With KV_LEAF=app the services of one app read the same, shared path.
while read -r app svc; do
  kv_policy "$app" "$svc" | vault policy write "$app-$svc" -
done < "$APPS_FILE"

vault policy list
