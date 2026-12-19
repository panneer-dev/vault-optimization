#!/usr/bin/env bash
# License usage report for the POC Vault.
#   Part A: billable clients per auth mount        (sys/internal/counters/activity/monthly)
#   Part B: clients per application / microservice (sys/internal/counters/activity/export)
#   Part C: usage per microservice under Option E  (audit log: logins + secret reads by role)
# Output is plain text tables plus CSV files in ./report/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
OUT="${OUT:-$PWD/report}"; mkdir -p "$OUT"
START="$(date -u +%Y-%m-01T00:00:00Z)"
END="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "=== A. Billable clients this month, by auth mount (activity/monthly) ==="
vault read -format=json sys/internal/counters/activity/monthly > "$OUT/monthly.json"
jq -r '
  ["mount_path","entity_clients","non_entity_clients","total_clients"],
  ( .data.by_namespace[]?.mounts[]? |
    [.mount_path, .counts.entity_clients, .counts.non_entity_clients, .counts.clients] ),
  ["TOTAL", .data.entity_clients, .data.non_entity_clients, .data.clients]
  | @tsv' "$OUT/monthly.json" | column -t

echo
echo "=== B. Client records this month (activity/export, may lag ~20 min) ==="
curl -sf -H "X-Vault-Token: $VAULT_TOKEN" \
  "$VAULT_ADDR/v1/sys/internal/counters/activity/export?start_time=$START&end_time=$END&format=json" \
  > "$OUT/export.jsonl"

# One row per billable client. Option E rows carry the app entity name; Option D rows
# carry the service account from Kubernetes-auth alias metadata.
jq -r -s '
  ["model","mount","client_id","application","microservice"],
  ( .[] | select(.mount_type=="jwt" or .mount_type=="kubernetes") |
    [ (if .mount_type=="jwt" then "E per-app" else "D per-microservice" end),
      .mount_path, .client_id[0:8],
      ( .entity_metadata.app // .entity_alias_metadata.service_account_namespace // .entity_alias_name ),
      ( if .mount_type=="jwt" then "(all services of app)" else (.entity_alias_metadata.service_account_name // "?") end ) ] )
  | @tsv' "$OUT/export.jsonl" | tee "$OUT/clients.tsv" | column -t -s $'\t'

echo
echo "--- Summary: billable clients per application, per model ---"
jq -r -s '
  ( ["application","option_E_clients","option_D_clients"] | @tsv ),
  ( [ .[] | select(.mount_type=="jwt" or .mount_type=="kubernetes") |
      { model: (if .mount_type=="jwt" then "E" else "D" end),
        app: ( .entity_metadata.app // .entity_alias_metadata.service_account_namespace // .entity_alias_name ) } ]
    | group_by(.app)[] |
      [ .[0].app, ([ .[] | select(.model=="E") ] | length), ([ .[] | select(.model=="D") ] | length) ] | @tsv )
' "$OUT/export.jsonl" | tee "$OUT/clients-per-app.tsv" | column -t

echo
echo "=== C. Option E usage per microservice (audit log; not billable, for chargeback/visibility) ==="
kubectl -n vault exec vault-0 -- cat /tmp/vault-audit.log > "$OUT/audit.log"
jq -r -s '
  [ .[] | select(.type=="response" and .auth.metadata.app_namespace != null) |
    { app: .auth.metadata.app_namespace,
      svc: (.auth.metadata.service_account // .auth.metadata.role),
      login: ((.request.path // "") | test("^auth/.*/login$")),
      read:  ((.request.path // "") | startswith("kv/data/")) } ]
  | group_by([.app,.svc]) | .[] |
    [ .[0].app, .[0].svc, ([.[]|select(.login)]|length), ([.[]|select(.read)]|length) ]
  | @tsv' "$OUT/audit.log" \
  | (echo -e "application\tmicroservice\tlogins\tsecret_reads"; cat) | tee "$OUT/usage-per-microservice.tsv" | column -t

echo
echo "Files written to $OUT"
