#!/usr/bin/env bash
# Demo walkthrough (Option E): show the organisation, locations, environments, apps and services in KV,
# where the apps run, the login mounts and roles, the entities (the clients), the calls made to Vault,
# and the client count. Read-only, apart from step 5, which logs in as existing apps (adds no clients).
# Run after the Option E steps; steps that need scripts/09-multi-env.sh or 10-second-cluster.sh are
# skipped when those weren't run.
#   scripts/11-demo-walkthrough.sh           all steps, pausing after each (press Enter)
#   NO_PAUSE=1 scripts/11-demo-walkthrough.sh   all steps without pausing
#   scripts/11-demo-walkthrough.sh 4          one step only (0-7)
# Every command is printed before it runs, so it can be copied and typed live instead.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
C2="${CLUSTER2_NAME:-vso-poc-2}"
DC2="${CLUSTER2_DC:-us-west}"
APP="${DEMO_APP:-payments}"; SVC="${DEMO_SVC:-payments-api}"; APP2="${DEMO_APP2:-orders}"
k2() { if [ "$KUBE_ACCESS" = exec ]; then KUBE_NODE="$C2" kubectl "$@"; else command kubectl --context "$C2" "$@"; fi; }
have_c2() { container inspect "$C2" >/dev/null 2>&1 && k2 get ns "$APP" >/dev/null 2>&1; }
ORG_PATH="$KV_MOUNT/$KV_ORG"

title() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
run()   { printf '\033[36m$ %s\033[0m\n' "$*"; eval "$@" || echo "(command failed, see above)"; }
pause() { [ -n "${NO_PAUSE:-}" ] || [ -n "${ONLY:-}" ] || { read -r -p "-- Enter for the next step --" _ </dev/tty || true; }; }

step0() {
  title "0. Clusters"
  run "kubectl get nodes"
  if have_c2; then run "k2 get nodes"; else echo "(no second cluster $C2: us-west steps are skipped)"; fi
}
step1() {
  title "1. Organisation -> locations -> environments -> app numbers -> services (KV)"
  run "vault kv list $ORG_PATH"
  run "vault kv list $ORG_PATH/$KV_DC"
  run "vault kv list $ORG_PATH/$KV_DC/$KV_ENV"
  run "vault kv list $ORG_PATH/$KV_DC/$KV_ENV/$(app_no "$APP")"
  run "cat '$APP_NUMBERS_FILE'"
}
step2() {
  title "2. Where the apps run (one namespace per app per environment)"
  run "kubectl get vaultauth -A"
  have_c2 && run "k2 get vaultauth -A"
  return 0
}
step3() {
  title "3. Login mounts (one per environment), roles (one per service) and policies"
  run "vault auth list"
  run "vault list auth/jwt-k8s/role"
  vault read auth/jwt-k8s-qa/config >/dev/null 2>&1 && run "vault list auth/jwt-k8s-qa/role"
  run "vault read auth/jwt-k8s/role/$SVC"
  run "vault policy read $APP-$SVC"
  return 0
}
step4() {
  title "4. Entities: these are the clients"
  run "vault list identity/entity/name"
  for a in "$APP" "$APP2"; do
    run "vault read -format=json identity/entity/name/app-$a | jq '.data | {id, name, aliases: [.aliases[] | {mount_path, name}]}'"
  done
  echo "One ID per application, with one alias per environment mount."
}
step5() {
  title "5. Same app, two locations, same entity (logs in as $APP/$SVC)"
  local id e w
  id="$(vault read -format=json "identity/entity/name/app-$APP" | jq -r .data.id)"
  echo "app-$APP entity ID: $id"
  run "E=\$(kubectl -n $APP create token $SVC --audience vault --duration 10m)"
  run "vault write -format=json auth/jwt-k8s/login role=$SVC jwt=\"\$E\" | jq -r .auth.entity_id"
  if have_c2; then
    run "W=\$(k2 -n $APP create token $SVC --audience vault --duration 10m)"
    run "vault write -format=json auth/jwt-k8s/login role=$SVC-$DC2 jwt=\"\$W\" | jq -r .auth.entity_id"
  fi
  echo "Each login prints the same ID as above."
}
step6() {
  title "6. Calls made to Vault (audit log): many calls, one ID per application"
  local q='select(.type=="response" and .auth.metadata.service_account != null) | [.time[0:19], .auth.metadata.app_namespace, .auth.metadata.service_account, .request.path, .auth.entity_id[0:8]] | @tsv'
  if [ "$VAULT_MODE" = local ]; then
    run "kubectl -n vault exec vault-0 -- cat /tmp/vault-audit.log | jq -r '$q' | tail -20"
    run "kubectl -n vault exec vault-0 -- cat /tmp/vault-audit.log | jq -r 'select(.type==\"response\" and .auth.metadata.service_account != null) | .auth.entity_id' | sort | uniq -c"
  else
    echo "(external Vault: ask the platform team for an audit log extract, then: jq -r '$q' audit.log)"
  fi
}
step7() {
  title "7. The count"
  run "'$ROOT/scripts/04-license-report.sh'"
}

ONLY="${1:-}"
if [ -n "$ONLY" ]; then
  case "$ONLY" in [0-7]) "step$ONLY" ;; *) echo "usage: $0 [0-7]" >&2; exit 1 ;; esac
else
  for i in 0 1 2 3 4 5 6 7; do "step$i"; [ "$i" = 7 ] || pause; done
fi
