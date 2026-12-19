#!/usr/bin/env bash
# Database secrets engine for the dynamic / rotating password examples (payments-ledger).
#   database/creds/payments-ledger               dynamic: a new Postgres user per lease (TTL 1m, max 2m for the demo)
#   database/static-creds/payments-ledger-static static: Vault rotates ledger_static's password every 60s
# The payments-ledger policy gains read on both paths, plus lease renew/revoke for VSO.
# Needs the Postgres from apps/db/postgres.yaml, reachable FROM Vault: local Vault targets only.
set -euo pipefail
. "$(dirname "$0")/00-env.sh"
require_vault || exit 1
DB_URL="${DB_URL:-postgres.db.svc.cluster.local:5432/app}"

vault secrets enable -path=database database 2>/dev/null || true
vault write database/config/poc-postgres \
  plugin_name=postgresql-database-plugin \
  connection_url="postgresql://{{username}}:{{password}}@$DB_URL?sslmode=disable" \
  allowed_roles="payments-ledger,payments-ledger-static" \
  username=postgres password=poc-root-password

vault write database/roles/payments-ledger \
  db_name=poc-postgres \
  creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}'; GRANT SELECT, INSERT ON ledger TO \"{{name}}\"; GRANT USAGE, SELECT ON SEQUENCE ledger_id_seq TO \"{{name}}\";" \
  revocation_statements="REVOKE ALL ON ledger FROM \"{{name}}\"; REVOKE ALL ON SEQUENCE ledger_id_seq FROM \"{{name}}\"; DROP ROLE IF EXISTS \"{{name}}\";" \
  default_ttl=1m max_ttl=2m

vault write database/static-roles/payments-ledger-static \
  db_name=poc-postgres username=ledger_static rotation_period=60s

# payments-ledger: its own KV path (as in vault/01-base.sh) plus its database paths.
vault policy write payments-payments-ledger - <<'POL'
path "kv/data/poc/payments/payments-ledger" { capabilities = ["read"] }
path "kv/metadata/poc/payments/payments-ledger" { capabilities = ["read"] }
path "database/creds/payments-ledger" { capabilities = ["read"] }
path "database/static-creds/payments-ledger-static" { capabilities = ["read"] }
path "sys/leases/renew" { capabilities = ["update"] }
path "sys/leases/revoke" { capabilities = ["update"] }
POL
vault read -format=json database/static-creds/payments-ledger-static | jq '{username: .data.username, ttl: .data.ttl, rotation_period: .data.rotation_period}'
