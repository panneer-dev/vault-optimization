#!/usr/bin/env bash
# Removes the GitOps example. Keeps Argo CD unless "all" is given.
#   scripts/99-clean.sh        the ApplicationSet, its namespaces, and the Vault mount, roles, policies, entities, KV paths
#   scripts/99-clean.sh all    also Argo CD, the Git server and the admission policy
set -euo pipefail
. "$(dirname "$0")/lib.sh"
kubectl -n argocd delete applicationset app-secrets --ignore-not-found --wait=true
for i in $(seq 1 18); do [ -z "$(kubectl -n argocd get applications -l gitops.poc/app -o name 2>/dev/null)" ] && break; sleep 10; done
kubectl delete namespace -l gitops.poc/managed=true --ignore-not-found --wait=true   # backstop if Argo CD did not prune
if require_vault 2>/dev/null; then
  for f in "$GITOPS_ROOT"/inventory/apps/*.json; do
    app="$(jq -r .app "$f")"
    for env in $(app_envs "$f"); do
      vault delete "identity/entity/name/$(app_entity "$app" "$env")" >/dev/null 2>&1 || true
      for p in $(jq -r '.services[].secrets[].path' "$f"); do vault kv metadata delete "kv/$GITOPS_KV_PREFIX/$env/$p" >/dev/null 2>&1 || true; done
    done
  done
  for p in $(vault policy list 2>/dev/null | grep '^gitops-' || true); do vault policy delete "$p" >/dev/null; done
  vault auth disable "$GITOPS_MOUNT" >/dev/null 2>&1 || true   # also removes its roles and aliases
fi
if [ "${1:-}" = all ]; then
  kubectl delete -f "$GITOPS_ROOT/policy/vaultauth-shape.yaml" --ignore-not-found
  helm uninstall argocd -n argocd 2>/dev/null || true
  kubectl delete namespace argocd --ignore-not-found --wait=true
fi
echo "GitOps example removed${1:+ (all)}"
