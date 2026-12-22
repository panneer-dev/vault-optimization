#!/usr/bin/env bash
# License usage report for the POC Vault.
#   Part A: billable clients per auth mount        (sys/internal/counters/activity/monthly)
#   Part B: clients per application / microservice (sys/internal/counters/activity/export)
#   Part C: usage per microservice under Option E  (audit log: logins + secret reads by role)
# Output is plain text tables plus CSV files in ./report/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
require_vault || exit 1
OUT="${OUT:-$PWD/report}"; mkdir -p "$OUT"
START="$(date -u +%Y-%m-01T00:00:00Z)"
END="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "=== A. Billable clients this month, by auth mount (activity/monthly) ==="
# Counters live in the root namespace; the export filters by namespace when one is sent.
if ! env -u VAULT_NAMESPACE vault read -format=json sys/internal/counters/activity/monthly > "$OUT/monthly.json" 2>"$OUT/monthly.err"; then
  echo "activity/monthly not available: $(cat "$OUT/monthly.err")"; echo '{"data":{}}' > "$OUT/monthly.json"
fi
jq -r '
  ["mount_path","entity_clients","non_entity_clients","total_clients"],
  ( .data.by_namespace[]?.mounts[]? |
    [.mount_path, .counts.entity_clients, .counts.non_entity_clients, .counts.clients] ),
  ["TOTAL", .data.entity_clients, .data.non_entity_clients, .data.clients]
  | @tsv' "$OUT/monthly.json" | column -t

echo
echo "=== B. Client records this month (activity/export, may lag ~20 min) ==="
curl -sf ${VAULT_CACERT:+--cacert "$VAULT_CACERT"} -H "X-Vault-Token: ${VAULT_TOKEN:-$(cat ~/.vault-token)}" \
  ${VAULT_NAMESPACE:+-H "X-Vault-Namespace: $VAULT_NAMESPACE"} \
  "$VAULT_ADDR/v1/sys/internal/counters/activity/export?start_time=$START&end_time=$END&format=json" \
  > "$OUT/export.jsonl" || : > "$OUT/export.jsonl"

# Community fallback: if the export returned nothing for the current month, build the same
# records from the identity store. Each entity with an alias on a POC auth mount is one client
# once it has logged in this month (VSO logs in every few minutes, so all of them have).
if ! jq -e -s 'map(select(.mount_path | test("jwt-k8s|kubernetes"))) | length > 0' "$OUT/export.jsonl" >/dev/null 2>&1; then
  echo "(export empty for this month, as on Vault Community; using the identity store instead)"
  : > "$OUT/export.jsonl"
  for id in $(vault list -format=json identity/entity/id 2>/dev/null | jq -r '.[]'); do
    vault read -format=json "identity/entity/id/$id" | jq -c '
      .data as $e | $e.aliases[]? | select(.mount_path | test("jwt-k8s|kubernetes")) |
      { client_id: $e.id, entity_name: $e.name, entity_metadata: ($e.metadata // {}),
        entity_alias_name: .name, entity_alias_metadata: (.metadata // {}),
        mount_type: .mount_type, mount_path: .mount_path }' >> "$OUT/export.jsonl"
  done
fi

# Option E mounts: jwt-k8s, one jwt-k8s-<env> per environment (scripts/09-multi-env.sh), and
# jwt-k8s-xns for another namespace of an app (scripts/08-cross-namespace.sh). The second cluster
# (scripts/10-second-cluster.sh) adds its keys to these mounts, not new mounts.
# jwt-k8s-svc is the Option D JWT mount.
JQ_DEFS='def isE: (.mount_path | test("jwt-k8s(-[a-z0-9-]+)?/$")) and ((.mount_path | test("jwt-k8s-svc/$")) | not);
         def app: (.entity_metadata.app // .entity_alias_metadata.service_account_namespace // .entity_alias_name);'
# One row per client and alias. Option E rows carry the app entity name and the alias (the
# namespace, so the environment shows); Option D rows carry the service account from alias metadata.
# An entity with several aliases (one per environment mount) is still ONE client: same client_id.
jq -r -s "$JQ_DEFS"'
  ["model","mount","alias","client_id","application","microservice"],
  ( .[] | select(.mount_path | test("jwt-k8s|kubernetes")) |
    [ (if isE then "E per-app" else "D per-microservice" end),
      .mount_path, (.entity_alias_name // "?"), .client_id[0:8], app,
      ( if isE then "(all services of app)" else (.entity_alias_metadata.service_account_name // "?") end ) ] )
  | @tsv' "$OUT/export.jsonl" | tee "$OUT/clients.tsv" | column -t -s $'\t'

echo
echo "--- Summary: billable clients per application, per model (unique client_id) ---"
jq -r -s "$JQ_DEFS"'
  ( ["application","option_E_clients","option_D_clients","aliases_seen"] | @tsv ),
  ( [ .[] | select(.mount_path | test("jwt-k8s|kubernetes")) |
      { model: (if isE then "E" else "D" end), app: app, id: .client_id, alias: (.entity_alias_name // "?") } ]
    | group_by(.app)[] |
      [ .[0].app,
        ([ .[] | select(.model=="E") | .id ] | unique | length),
        ([ .[] | select(.model=="D") | .id ] | unique | length),
        ([ .[] | .alias ] | unique | join(",")) ] | @tsv ),
  ( [ .[] | select(.mount_path | test("jwt-k8s|kubernetes")) | .client_id ] | unique | length |
      ["TOTAL unique clients", tostring, "", ""] | @tsv )
' "$OUT/export.jsonl" | tee "$OUT/clients-per-app.tsv" | column -t -s $'\t'

echo
echo "=== C. Option E usage per microservice (audit log; not billable, for chargeback/visibility) ==="
if [ "$AUDIT_SOURCE" = pod ]; then
  kubectl -n vault exec vault-0 -- cat /tmp/vault-audit.log > "$OUT/audit.log"
elif [ -n "${AUDIT_LOG_FILE:-}" ]; then
  cp "$AUDIT_LOG_FILE" "$OUT/audit.log"
else
  echo "(skipped: set AUDIT_LOG_FILE to an audit log extract from the platform team)"; : > "$OUT/audit.log"
fi
jq -r -s '
  [ .[] | select(.type=="response" and .auth.metadata.app_namespace != null) |
    { app: .auth.metadata.app_namespace,
      svc: (.auth.metadata.service_account // .auth.metadata.role),
      login: ((.request.path // "") | test("^auth/.*/login$")),
      read:  ((.request.path // "") | startswith($kvm + "/data/")) } ]
  | group_by([.app,.svc]) | .[] |
    [ .[0].app, .[0].svc, ([.[]|select(.login)]|length), ([.[]|select(.read)]|length) ]
  | @tsv' --arg kvm "$KV_MOUNT" "$OUT/audit.log" \
  | (echo -e "application\tmicroservice\tlogins\tsecret_reads"; cat) | tee "$OUT/usage-per-microservice.tsv" | column -t

echo
echo "Files written to $OUT"
