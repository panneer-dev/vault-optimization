#!/usr/bin/env bash
# Creates the kind cluster, installs Vault Enterprise (dev mode) and VSO.
# Needs: kind, kubectl, helm, jq, vault CLI, and VAULT_LICENSE exported (Enterprise trial or non-prod licence).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${VAULT_LICENSE:?export VAULT_LICENSE first}"

kind create cluster --config "$ROOT/platform/kind-cluster.yaml"
kubectl apply -f "$ROOT/platform/oidc-discovery-rbac.yaml"

helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
helm repo update hashicorp

kubectl create namespace vault
kubectl -n vault create secret generic vault-ent-license --from-literal=license="$VAULT_LICENSE"
helm install vault hashicorp/vault -n vault -f "$ROOT/platform/vault-values.yaml"
kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=180s

helm install vault-secrets-operator hashicorp/vault-secrets-operator \
  -n vault-secrets-operator-system --create-namespace -f "$ROOT/platform/vso-values.yaml"
kubectl -n vault-secrets-operator-system rollout status deploy --timeout=180s

echo "Now run in another terminal:  kubectl -n vault port-forward svc/vault 8200:8200"
