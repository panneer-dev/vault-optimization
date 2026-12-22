#!/usr/bin/env bash
# Removes the GitOps example. Keeps Argo CD unless "all" is given.
#   scripts/99-clean.sh        the ApplicationSet, its namespaces, and the Vault mounts, roles, policies, entities, KV paths (the secret mount itself stays)
#   scripts/99-clean.sh all    also Argo CD, the Git server and the admission policy
set -euo pipefail
. "$(dirname "$0")/lib.sh"
kubectl -n argocd delete applicationset app-secrets --ignore-not-found --wait=true
for i in $(seq 1 18); do [ -z "$(kubectl -n argocd get applications -l gitops.poc/app -o name 2>/dev/null)" ] && break; sleep 10; done
kubectl delete namespace -l gitops.poc/managed=true --ignore-not-found --wait=true   # backstop if Argo CD did not prune
if require_vault 2>/dev/null; then
  for f in "$GITOPS_ROOT"/inventory/apps/*.json; do
    app="$(jq -r .app "$f")"
    vault delete "identity/entity/name/$(app_entity "$app")" >/dev/null 2>&1 || true
    for loc in $(tier_locations); do for env in $(app_envs "$f"); do for svc in $(jq -r '.services[].name' "$f"); do
      vault kv metadata delete "$GITOPS_KV_MOUNT/$(gitops_kv_path "$loc" "$env" "$f" "$svc")" >/dev/null 2>&1 || true
    done; done; done
    for env in $(app_envs "$f"); do vault auth disable "$(env_mount "$env")" >/dev/null 2>&1 || true; done   # also removes roles and aliases
  done
  for p in $(vault policy list 2>/dev/null | grep '^gitops-' || true); do vault policy delete "$p" >/dev/null; done
fi
if [ "${1:-}" = all ]; then
  kubectl delete -f "$GITOPS_ROOT/policy/vaultauth-shape.yaml" --ignore-not-found
  helm uninstall argocd -n argocd 2>/dev/null || true
  kubectl delete namespace argocd --ignore-not-found --wait=true
fi
echo "GitOps example removed${1:+ (all)}"
