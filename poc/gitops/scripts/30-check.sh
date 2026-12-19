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
    for s in $(jq -r '.services[].secrets[].name' "$f"); do kubectl -n "$ns" get secret "$s" >/dev/null 2>&1 || missing=$((missing+1)); done; done; done
  [ "$missing" = 0 ] && break; sleep 10
done

echo "== Every secret in Git is synced into its namespace"
for f in $FILES; do
  app="$(jq -r .app "$f")"
  for env in $(app_envs "$f"); do
    ns="$(app_ns "$app" "$env")"
    for s in $(jq -r '.services[].secrets[].name' "$f"); do
      kubectl -n "$ns" get secret "$s" >/dev/null 2>&1 && ok "$ns/$s synced" || bad "$ns/$s missing"
    done
  done
done

echo "== Logins land on the app's entity, and only on the microservice's own role"
F1="$(echo "$FILES" | head -1)"; F2="$(echo "$FILES" | sed -n 2p)"
app="$(jq -r .app "$F1")"; env="$(app_envs "$F1" | head -1)"; ns="$(app_ns "$app" "$env")"
svc="$(jq -r '.services[0].name' "$F1")"; svc2="$(jq -r '.services[1].name // empty' "$F1")"
ent="$(app_entity "$app" "$env")"
EID="$(vault read -format=json "identity/entity/name/$ent" | jq -r .data.id)"
T="$(kubectl -n "$ns" create token "$svc" --audience vault --duration 10m)"
LE="$(vault write -format=json "auth/$GITOPS_MOUNT/login" role="$ns-$svc" jwt="$T" | jq -r .auth.entity_id)"
[ "$LE" = "$EID" ] && ok "$ns/$svc lands on $ent" || bad "$ns/$svc landed on $LE, not $ent ($EID)"
if [ -n "$svc2" ]; then
  T2="$(kubectl -n "$ns" create token "$svc2" --audience vault --duration 10m)"
  LE2="$(vault write -format=json "auth/$GITOPS_MOUNT/login" role="$ns-$svc2" jwt="$T2" | jq -r .auth.entity_id)"
  [ "$LE2" = "$EID" ] && ok "$ns/$svc2 lands on the same entity: one client for the app in $env" || bad "$ns/$svc2 landed on $LE2"
  if vault write "auth/$GITOPS_MOUNT/login" role="$ns-$svc2" jwt="$T" >/dev/null 2>&1; then bad "$svc's token accepted by $svc2's role"
  else ok "$svc's token refused by $svc2's role (bound to namespace and service account)"; fi
fi
if [ -n "$F2" ]; then
  app2="$(jq -r .app "$F2")"; ns2="$(app_ns "$app2" "$env")"; s2="$(jq -r '.services[0].name' "$F2")"
  if vault write "auth/$GITOPS_MOUNT/login" role="$ns2-$s2" jwt="$T" >/dev/null 2>&1; then bad "$app token accepted by $app2's role"
  else ok "$ns/$svc's token refused by $ns2-$s2 (another app)"; fi

  echo "== Admission policy refuses a VaultAuth pointed at another app's role"
  if out="$(kubectl apply --dry-run=server -f - 2>&1 <<YAML
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: borrowed-role, namespace: $ns}
spec: {method: jwt, mount: $GITOPS_MOUNT, jwt: {role: $ns2-$s2, serviceAccount: $svc, audiences: [vault]}}
YAML
)"; then bad "VaultAuth with role $ns2-$s2 in $ns was admitted"
  else echo "$out" | grep -q gitops-vaultauth-shape && ok "VaultAuth with another app's role refused: $(echo "$out" | tail -1 | cut -c1-120)" || bad "refused, but not by the policy: $out"; fi
fi

echo "== Client count: one entity per app per environment"
expected=0; for f in $FILES; do expected=$((expected + $(app_envs "$f" | wc -l))); done
actual=0
for e in $(vault list -format=json identity/entity/name | jq -r '.[]' | grep '^app-' || true); do
  vault read -format=json "identity/entity/name/$e" | jq -e '.data.metadata.model == "gitops" and (.data.disabled | not)' >/dev/null && actual=$((actual+1))
done
roles="$(vault list -format=json "auth/$GITOPS_MOUNT/role" | jq length)"
[ "$actual" = "$expected" ] && ok "$actual app entities for $expected app-environments ($roles roles, which add no clients)" || bad "$actual app entities, expected $expected"
echo
echo "Result: $pass passed, $fail failed"
[ "$fail" = 0 ]
