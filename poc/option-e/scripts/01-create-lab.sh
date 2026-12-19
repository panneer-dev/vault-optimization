#!/usr/bin/env bash
# Creates the POC cluster, installs Vault (dev mode) and VSO.
#   RUNTIME=apple (default): Apple container cluster with Calico, see platform/apple-container/
#   RUNTIME=kind:            kind cluster with its default CNI
#   VAULT_EDITION=ce (default): Vault Community, no licence needed
#   VAULT_EDITION=ent:          Vault Enterprise, needs VAULT_LICENSE
# Needs: kubectl, helm, jq, vault CLI; plus Apple container + socat (apple) or docker + kind (kind).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUNTIME="${RUNTIME:-apple}"
VAULT_EDITION="${VAULT_EDITION:-ce}"
export CLUSTER_NAME="${CLUSTER_NAME:-vso-poc}"

case "$RUNTIME" in
  apple) "$ROOT/platform/apple-container/install-cluster.sh" create ;;
  kind)  kind create cluster --config "$ROOT/platform/kind/kind-cluster.yaml"
         kubectl config use-context "kind-$CLUSTER_NAME" ;;
  *) echo "RUNTIME must be apple or kind" >&2; exit 1 ;;
esac

kubectl apply -f "$ROOT/platform/oidc-discovery-rbac.yaml"
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update hashicorp

kubectl create namespace vault --dry-run=client -o yaml | kubectl apply -f -
if [ "$VAULT_EDITION" = ent ]; then
  : "${VAULT_LICENSE:?export VAULT_LICENSE for VAULT_EDITION=ent}"
  kubectl -n vault create secret generic vault-ent-license --from-literal=license="$VAULT_LICENSE"
  helm install vault hashicorp/vault -n vault -f "$ROOT/platform/vault-values-ent.yaml"
else
  helm install vault hashicorp/vault -n vault -f "$ROOT/platform/vault-values.yaml"
fi
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=300s

helm install vault-secrets-operator hashicorp/vault-secrets-operator \
  -n vault-secrets-operator-system --create-namespace -f "$ROOT/platform/vso-values.yaml"
kubectl -n vault-secrets-operator-system rollout status deploy --timeout=300s

echo "Now run in another terminal:  kubectl -n vault port-forward svc/vault 8200:8200"
echo "(port-forward goes through the API server, so it also works over the container exec tunnel)"
