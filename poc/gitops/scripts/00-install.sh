#!/usr/bin/env bash
# Installs the GitOps side on the lab cluster: Argo CD, an in-cluster Git server, the admission
# policy, the cluster registration and the ApplicationSet. Run after the Option E lab exists
# (../option-e/scripts/01-create-lab.sh: Vault and VSO installed). Then run 10-vault-sync.sh.
#   scripts/00-install.sh
# Settings: ARGOCD_CHART_VERSION (default latest), GIT_IMAGE (default alpine/git:latest)
set -euo pipefail
. "$(dirname "$0")/lib.sh"
R="$GITOPS_ROOT"
kubectl get crd vaultauths.secrets.hashicorp.com >/dev/null 2>&1 || {
  echo "VSO is not installed. Run ../option-e/scripts/01-create-lab.sh first." >&2; exit 1; }

echo "== Images: Argo CD, the Git server and the stand-in workload, loaded into the nodes from the Mac"
command helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
command helm repo update argo >/dev/null
preload_images $(chart_images argo/argo-cd "$ARGOCD_CHART_VERSION" -f "$R/platform/argocd-values.yaml") "$GIT_IMAGE" "$DEMO_IMAGE"

echo "== Argo CD"
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace \
  ${ARGOCD_CHART_VERSION:+--version "$ARGOCD_CHART_VERSION"} -f "$R/platform/argocd-values.yaml"
kubectl -n argocd wait --for=condition=Available deploy --all --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

echo "== In-cluster Git server (the nodes cannot reach GitHub)"
subst "$R/platform/git-server.yaml" | kubectl apply -f -
kubectl -n argocd rollout status deploy/gitops-git --timeout=180s
"$R/scripts/20-publish.sh"

echo "== Admission policy: a VaultAuth may only use its own environment's mount and its own role"
kubectl apply -f "$R/policy/vaultauth-shape.yaml"

echo "== Register the clusters from inventory/clusters (the lab: Argo CD's own cluster)"
for f in "$R"/inventory/clusters/*.json; do
  name="$(jq -r .cluster "$f")"; tier="$(jq -r .vault "$f")"; server="$(jq -r .server "$f")"
  [ "$server" = https://kubernetes.default.svc ] || { echo "  skipping $name: only the in-cluster server is wired up in the lab"; continue; }
  kubectl apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: cluster-$name
  namespace: argocd
  labels: {argocd.argoproj.io/secret-type: cluster, vault-tier: $tier, location: $(jq -r .location "$f")}
stringData:
  name: $name
  server: $server
  config: '{"tlsClientConfig":{"insecure":false}}'
YAML
  echo "  $name ($tier)"
done

echo "== Project and ApplicationSet"
subst "$R/argocd/project.yaml" | kubectl apply -f -
subst "$R/argocd/applicationset.yaml" | kubectl apply -f -
echo
echo "Next: scripts/10-vault-sync.sh, then scripts/30-check.sh"
echo "Argo CD UI: ../option-e/scripts/forward.sh argocd argocd-server 8080 80, then http://127.0.0.1:8080"
echo "  user admin, password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
