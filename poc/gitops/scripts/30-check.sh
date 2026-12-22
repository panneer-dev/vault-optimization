#!/usr/bin/env bash
# Checks the GitOps example end to end. Run after 00-install.sh and 10-vault-sync.sh.
#   scripts/30-check.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"
require_vault || exit 1
pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
FILES="$(ls "$GITOPS_ROOT"/inventory/apps/*.json)"

if kubectl get crd applicationsets.argoproj.io >/dev/null 2>&1; then
  echo "== Argo CD applications (waiting up to 5 minutes for Synced and Healthy)"
  want=$(( $(echo "$FILES" | wc -l) * $(ls "$GITOPS_ROOT"/inventory/clusters/*.json | wc -l) ))
  for i in $(seq 1 30); do
    ready="$(kubectl -n argocd get applications -l gitops.poc/app -o json 2>/dev/null | jq '[.items[] | select(.status.sync.status=="Synced" and .status.health.status=="Healthy")] | length')"
    [ "${ready:-0}" -ge "$want" ] && break; sleep 10
  done
  kubectl -n argocd get applications -l gitops.poc/app
  [ "${ready:-0}" -ge "$want" ] && ok "$ready of $want applications Synced and Healthy" || bad "$ready of $want applications Synced and Healthy"
else
  echo "== Argo CD is not installed: checking what 25-apply-without-argocd.sh applied"
fi
echo "== Waiting up to 3 minutes for VSO to sync"
for i in $(seq 1 18); do
  missing=0
  for f in $FILES; do app="$(jq -r .app "$f")"; for env in $(app_envs "$f"); do ns="$(app_ns "$app" "$env")"
    for s in $(jq -r '.services[].name' "$f"); do kubectl -n "$ns" get secret "$s-secrets" >/dev/null 2>&1 || missing=$((missing+1)); done; done; done
  [ "$missing" = 0 ] && break; sleep 10
done

echo "== Every secret in Git is synced into its namespace"
for f in $FILES; do
  app="$(jq -r .app "$f")"
  for env in $(app_envs "$f"); do
    ns="$(app_ns "$app" "$env")"
    for s in $(jq -r '.services[].name' "$f"); do
      kubectl -n "$ns" get secret "$s-secrets" >/dev/null 2>&1 && ok "$ns/$s-secrets synced" || bad "$ns/$s-secrets missing"
    done
  done
done

echo "== Logins land on the app's one entity, and only on the microservice's own role"
F1="$(echo "$FILES" | head -1)"; F2="$(echo "$FILES" | sed -n 2p)"; LOC="$(lab_location)"
app="$(jq -r .app "$F1")"; env="$(app_envs "$F1" | head -1)"; env2="$(app_envs "$F1" | sed -n 2p)"
ns="$(app_ns "$app" "$env")"; m="$(env_mount "$env")"
svc="$(jq -r '.services[0].name' "$F1")"; svc2="$(jq -r '.services[1].name // empty' "$F1")"
ent="$(app_entity "$app")"
EID="$(vault read -format=json "identity/entity/name/$ent" | jq -r .data.id)"
login() { vault write -format=json "auth/$1/login" role="$2" jwt="$3" 2>/dev/null | jq -r .auth.entity_id; }
T="$(kubectl -n "$ns" create token "$svc" --audience vault --duration 10m)"
LE="$(login "$m" "$(vault_role "$LOC" "$ns" "$svc")" "$T")"
[ "$LE" = "$EID" ] && ok "$ns/$svc lands on $ent" || bad "$ns/$svc landed on '$LE', not $ent ($EID)"
if [ -n "$svc2" ]; then
  T2="$(kubectl -n "$ns" create token "$svc2" --audience vault --duration 10m)"
  LE2="$(login "$m" "$(vault_role "$LOC" "$ns" "$svc2")" "$T2")"
  [ "$LE2" = "$EID" ] && ok "$ns/$svc2 lands on the same entity" || bad "$ns/$svc2 landed on '$LE2'"
  [ -z "$(login "$m" "$(vault_role "$LOC" "$ns" "$svc2")" "$T")" ] && ok "$svc's token refused by $svc2's role (bound to namespace and service account)" \
    || bad "$svc's token accepted by $svc2's role"
fi
if [ -n "$env2" ]; then
  ns2e="$(app_ns "$app" "$env2")"; m2="$(env_mount "$env2")"
  T3="$(kubectl -n "$ns2e" create token "$svc" --audience vault --duration 10m)"
  LE3="$(login "$m2" "$(vault_role "$LOC" "$ns2e" "$svc")" "$T3")"
  [ "$LE3" = "$EID" ] && ok "$ns2e/$svc logs in through $m2 and lands on the same $ent: environments are linked, one client" \
    || bad "$ns2e/$svc landed on '$LE3', not $ent"
  [ -z "$(login "$m2" "$(vault_role "$LOC" "$ns2e" "$svc")" "$T")" ] && ok "$env token refused by the $env2 role (environments stay separate)" \
    || bad "$env token accepted by the $env2 role"
fi
for other in $(tier_locations); do
  [ "$other" = "$LOC" ] && continue
  [ -z "$(login "$m" "$(vault_role "$other" "$ns" "$svc")" "$T")" ] && ok "$LOC token refused by the $other role (location bound by token issuer)" \
    || bad "$LOC token accepted by the $other role"
done
if [ -n "$F2" ]; then
  app2="$(jq -r .app "$F2")"; ns2="$(app_ns "$app2" "$env")"; s2="$(jq -r '.services[0].name' "$F2")"; r2="$(vault_role "$LOC" "$ns2" "$s2")"
  [ -z "$(login "$m" "$r2" "$T")" ] && ok "$ns/$svc's token refused by $r2 (another app)" || bad "$app token accepted by $app2's role"

  echo "== Admission policy refuses a VaultAuth pointed at another app's role"
  if out="$(kubectl apply --dry-run=server -f - 2>&1 <<YAML
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: borrowed-role, namespace: $ns}
spec: {method: jwt, mount: $m, jwt: {role: $r2, serviceAccount: $svc, audiences: [vault]}}
YAML
)"; then bad "VaultAuth with role $r2 in $ns was admitted"
  else echo "$out" | grep -q gitops-vaultauth-shape && ok "VaultAuth with another app's role refused: $(echo "$out" | tail -1 | cut -c1-120)" || bad "refused, but not by the policy: $out"; fi
fi

echo "== Client count: one entity per app, across every location and environment"
expected="$(echo "$FILES" | wc -l | tr -d ' ')"
actual=0
for e in $(vault list -format=json identity/entity/name | jq -r '.[]' | grep '^app-' || true); do
  vault read -format=json "identity/entity/name/$e" | jq -e '.data.metadata.model == "gitops" and (.data.disabled | not)' >/dev/null && actual=$((actual+1))
done
envs=0; for f in $FILES; do envs=$((envs + $(app_envs "$f" | wc -l))); done
[ "$actual" = "$expected" ] && ok "$actual app entities for $expected apps ($envs app-environments in $(tier_locations | wc -l | tr -d ' ') location(s))" \
  || bad "$actual app entities, expected $expected"
echo
echo "Result: $pass passed, $fail failed"
[ "$fail" = 0 ]
