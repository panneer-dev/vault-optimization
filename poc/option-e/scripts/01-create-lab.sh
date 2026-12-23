#!/usr/bin/env bash
# Creates the POC cluster (or reuses an existing one), installs Vault (dev mode) and VSO.
#   RUNTIME=apple (default): Apple container cluster with Calico, see platform/apple-container/
#   RUNTIME=kind:            kind cluster with its default CNI
#   VAULT_TARGET=local-oss (default): Vault Community in the cluster, no licence needed
#   VAULT_TARGET=local-ent:           Vault Enterprise in the cluster, needs VAULT_LICENSE
#   VAULT_TARGET=test-ent | external-ent: no Vault in the cluster; VSO points at that Vault
#   (profiles: config/targets/*.env)
#   WITH_REAL_APPS=true: also configure Vault (Option E) and deploy and test Gitea and Keycloak (local Vault only)
# Needs: jq, helm, socat, vault CLI (brew tap hashicorp/tap && brew install hashicorp/tap/vault; optional for a local Vault), Apple container (apple); kubectl + helm on the Mac only for KUBE_ACCESS=tunnel|direct or kind.
#   KUBE_ACCESS=exec (default): kubectl/helm run inside the node via container exec (lib/kube-access.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export RUNTIME="${RUNTIME:-apple}"
. "$ROOT/vault/00-env.sh"
export CLUSTER_NAME="${CLUSTER_NAME:-vso-poc}"

case "$RUNTIME" in
  apple) if [ "${SKIP_CLUSTER:-}" = 1 ]; then echo "SKIP_CLUSTER=1: using cluster $CLUSTER_NAME as it is"
         else "$ROOT/platform/apple-container/install-cluster.sh" create; fi ;;   # skips creation if it exists
  kind)  kind create cluster --config "$ROOT/platform/kind/kind-cluster.yaml"
         kubectl config use-context "kind-$CLUSTER_NAME" ;;
  *) echo "RUNTIME must be apple or kind" >&2; exit 1 ;;
esac

relay_start; trap relay_stop EXIT   # safety net: images the preload missed come through the Mac
kubectl apply -f "$ROOT/platform/oidc-discovery-rbac.yaml"
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update hashicorp
"$ROOT/scripts/preload-images.sh" vault vso || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2   # pulled on the Mac, imported into the nodes

VSO_ARGS=(-f "$ROOT/platform/vso-values.yaml" --set defaultVaultConnection.address="$VAULT_ADDR_IN_CLUSTER")
if [ "$VAULT_MODE" = local ]; then
  kubectl create namespace vault --dry-run=client -o yaml | kubectl apply -f -
  if [ "$VAULT_EDITION" = ent ]; then
    : "${VAULT_LICENSE:?export VAULT_LICENSE for VAULT_TARGET=local-ent}"
    kubectl -n vault create secret generic vault-ent-license --from-literal=license="$VAULT_LICENSE"
    helm install vault hashicorp/vault -n vault -f "$ROOT/platform/vault-values-ent.yaml"
  else
    helm install vault hashicorp/vault -n vault -f "$ROOT/platform/vault-values.yaml"
  fi
  kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=300s
  "$ROOT/scripts/forward.sh" vault vault 8200     # Vault API + UI on http://127.0.0.1:8200 (container exec, no API server)
else
  echo "VAULT_TARGET=$VAULT_TARGET: using the Vault at $VAULT_ADDR_IN_CLUSTER (namespace ${VAULT_NAMESPACE:-root})"
  if [ -n "${VAULT_CACERT:-}" ]; then
    kubectl create namespace vault-secrets-operator-system --dry-run=client -o yaml | kubectl apply -f -
    kubectl -n vault-secrets-operator-system create secret generic vault-ca \
      --from-file=ca.crt="$VAULT_CACERT" --dry-run=client -o yaml | kubectl apply -f -
    VSO_ARGS+=(--set defaultVaultConnection.caCertSecret=vault-ca)
  fi
fi

helm install vault-secrets-operator hashicorp/vault-secrets-operator \
  -n vault-secrets-operator-system --create-namespace ${VSO_ARGS[@]+"${VSO_ARGS[@]}"}
kubectl -n vault-secrets-operator-system rollout status deploy --timeout=300s

if [ "$VAULT_MODE" = local ]; then
  echo "Vault API and UI: http://127.0.0.1:8200 (token root). Restart the forward after a sleep: scripts/forward.sh vault vault 8200"
else
  echo "Now log in to $VAULT_ADDR (e.g. vault login -method=oidc) and run the vault/ scripts"
fi

if [ "${WITH_REAL_APPS:-false}" = true ]; then
  [ "$VAULT_MODE" = local ] || { echo "WITH_REAL_APPS needs the Vault in the cluster; with $VAULT_TARGET run vault/01-base.sh, vault/02-option-e-jwt.sh and scripts/12-real-apps.sh yourself" >&2; exit 1; }
  "$ROOT/vault/01-base.sh"
  "$ROOT/vault/02-option-e-jwt.sh"
  "$ROOT/scripts/12-real-apps.sh"
fi
