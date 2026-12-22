#!/usr/bin/env bash
# Checks for the CSI and database extras (scripts/06-csi-dynamic.sh). Prints PASS/FAIL per check.
#   TC-14  CSI: secrets are files in the pod, and no Kubernetes Secret holds them
#   TC-15  CSI: a KV rotation reaches the mounted file without a pod restart
#   TC-16  dynamic DB user: works, and VSO replaces it before max_ttl (new username)   [local Vault]
#   TC-17  static DB password: Vault rotates it, VSO and CSI pick it up, login works     [local Vault]
#   TC-18  licence: CSI and database secrets add no client (same app entity, same count)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
csi_file() { kubectl -n payments exec deploy/payments-ledger-csi -- cat "/mnt/secrets/$1" 2>/dev/null; }
sec() { kubectl -n payments get secret "$1" -o jsonpath="{.data.$2}" 2>/dev/null | base64 -d; }
pg_login() { kubectl -n db exec deploy/postgres -- env PGPASSWORD="$2" psql -h 127.0.0.1 -U "$1" -d app -tAc 'select current_user' 2>/dev/null | tr -d '[:space:]'; }
clients() { vault read -format=json sys/internal/counters/activity/monthly 2>/dev/null | jq '.data.clients // 0'; }
DB=off; kubectl -n payments get vaultdynamicsecret payments-ledger-db-dynamic >/dev/null 2>&1 && DB=on
before_clients="$(clients)"
entities_before="$(vault list -format=json identity/entity/id 2>/dev/null | jq length)"

echo "== TC-14 secrets mounted as files, no Kubernetes Secret"
LEDGER_KV="$KV_MOUNT/$(kv_path payments payments-ledger)"
want="$(vault kv get -field=DB_PASSWORD "$LEDGER_KV")"
[ -n "$want" ] && [ "$(csi_file DB_PASSWORD)" = "$want" ] && ok "DB_PASSWORD file matches Vault" || bad "DB_PASSWORD file does not match Vault"
if kubectl -n payments get secret -o name | grep -qi csi; then bad "a Kubernetes Secret was created for the CSI mount"; else ok "no Kubernetes Secret for the CSI mount (syncSecret off)"; fi
pod_before="$(kubectl -n payments get pod -l app.kubernetes.io/name=payments-ledger-csi -o jsonpath='{.items[0].metadata.name}')"

echo "== TC-15 KV rotation reaches the file (driver polls every 30s)"
v="$(( $(csi_file SECRET_VERSION || echo 1) + 1 ))"
vault kv patch "$LEDGER_KV" SECRET_VERSION="$v" >/dev/null
for i in $(seq 1 12); do [ "$(csi_file SECRET_VERSION)" = "$v" ] && break; sleep 10; done
[ "$(csi_file SECRET_VERSION)" = "$v" ] && ok "file shows SECRET_VERSION=$v" || bad "file still at $(csi_file SECRET_VERSION) after 2 minutes"
pod_after="$(kubectl -n payments get pod -l app.kubernetes.io/name=payments-ledger-csi -o jsonpath='{.items[0].metadata.name}')"
[ "$pod_before" = "$pod_after" ] && ok "same pod, no restart needed" || bad "pod was replaced"

if [ "$DB" = on ]; then
  echo "== TC-16 dynamic database user"
  u1="$(sec payments-ledger-db-dynamic username)"; p1="$(sec payments-ledger-db-dynamic password)"
  [ -n "$u1" ] && [ "$(pg_login "$u1" "$p1")" = "$u1" ] && ok "Postgres login as Vault-created user $u1" || bad "dynamic user login failed ($u1)"
  for i in $(seq 1 24); do u2="$(sec payments-ledger-db-dynamic username)"; [ -n "$u2" ] && [ "$u2" != "$u1" ] && break; sleep 10; done
  [ "$u2" != "$u1" ] && ok "VSO replaced the user before max_ttl: $u1 -> $u2" || bad "username unchanged after 4 minutes"
  sleep 15
  [ "$(pg_login "$u1" "$p1")" = "$u1" ] && bad "old user $u1 still logs in" || ok "old user $u1 no longer logs in"

  echo "== TC-17 rotating static password (rotation_period 60s)"
  s1="$(sec payments-ledger-db-static password)"
  for i in $(seq 1 18); do s2="$(sec payments-ledger-db-static password)"; [ -n "$s2" ] && [ "$s2" != "$s1" ] && break; sleep 10; done
  [ "$s2" != "$s1" ] && ok "VSO synced a rotated password for ledger_static" || bad "password unchanged after 3 minutes"
  [ "$(pg_login ledger_static "$s2")" = "ledger_static" ] && ok "ledger_static logs in with the new password" || bad "login with the new password failed"
  cur="$(vault read -field=password database/static-creds/payments-ledger-static)"
  for i in $(seq 1 9); do [ "$(csi_file STATIC_DB_PASSWORD)" = "$cur" ] && break; sleep 10; cur="$(vault read -field=password database/static-creds/payments-ledger-static)"; done
  [ "$(csi_file STATIC_DB_PASSWORD)" = "$cur" ] && ok "CSI file follows the rotation" || bad "CSI file behind the current password"
else
  echo "== TC-16/TC-17 skipped (database example runs with a local Vault only)"
fi

echo "== TC-18 licence: no new client"
after_clients="$(clients)"; entities_after="$(vault list -format=json identity/entity/id 2>/dev/null | jq length)"
[ "$before_clients" = "$after_clients" ] && ok "monthly clients unchanged ($after_clients)" || bad "monthly clients $before_clients -> $after_clients"
[ "$entities_before" = "$entities_after" ] && ok "entities unchanged ($entities_after)" || bad "entities $entities_before -> $entities_after"

echo
echo "Result: $pass passed, $fail failed"
