#!/usr/bin/env bash
# Base Vault setup: audit log, client counting, KV v2, seed secrets, per-microservice policies.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
require_vault || exit 1

# 1. Audit log (gives per-microservice usage under Option E). File lives inside the vault-0 pod.
vault audit enable file file_path=/tmp/vault-audit.log || true

# 2. Client counting. Enabled by default on Enterprise; explicit here so the POC also works on Community.
vault write sys/internal/counters/config enabled=enable retention_months=48

# 3. KV v2 at kv/, path convention kv/<env>/<app>/<service>
vault secrets enable -path=kv kv-v2 || true

while read -r app svc; do
  # Seed secret. orders-redis is the vendor product and needs a "password" key.
  if [[ "$svc" == *redis ]]; then
    vault kv put "kv/poc/$app/$svc" password="redis-$(openssl rand -hex 8)" SECRET_VERSION=1
  else
    vault kv put "kv/poc/$app/$svc" DB_USER="${svc//-/_}_user" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1
  fi

  # One policy per microservice: read its own path only.
  vault policy write "$app-$svc" - <<POL
path "kv/data/poc/$app/$svc" {
  capabilities = ["read"]
}
path "kv/metadata/poc/$app/$svc" {
  capabilities = ["read"]
}
POL
done < "$APPS_FILE"

vault policy list
