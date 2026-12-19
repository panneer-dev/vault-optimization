# Sourced by every poc/gitops script. Reuses the Option E POC's environment: VAULT_TARGET profiles,
# kubectl/helm through `container exec`, the vault CLI (Mac or vault-0 pod), DRY_RUN, offline images.
GITOPS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPTION_E="$GITOPS_ROOT/../option-e"
[ -f "$OPTION_E/vault/00-env.sh" ] || { echo "Expected the Option E POC next to this folder: $OPTION_E" >&2; return 1 2>/dev/null || exit 1; }
. "$OPTION_E/vault/00-env.sh"
. "$OPTION_E/vault/lib-jwt.sh"
command -v jq >/dev/null || { echo "jq is needed on the Mac (brew install jq)" >&2; return 1 2>/dev/null || exit 1; }

export GITOPS_MOUNT="${GITOPS_MOUNT:-jwt-gitops}"        # the platform's JWT mount for this example
export GITOPS_KV_PREFIX="${GITOPS_KV_PREFIX:-gitops}"    # secrets at kv/<prefix>/<env>/<path>
export GIT_IMAGE="${GIT_IMAGE:-alpine/git:latest}"
export GIT_URL="${GIT_URL:-git://gitops-git.argocd.svc.cluster.local/gitops.git}"
export ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-}"   # empty = latest; set to pin
DEMO_IMAGE="busybox:1.36"

# vault_tier: prod or nonprod for the Vault these scripts talk to, from the cluster inventory
# (the first cluster file; the lab has one). Override with VAULT_TIER.
vault_tier() {
  if [ -n "${VAULT_TIER:-}" ]; then echo "$VAULT_TIER"; return; fi
  local f; for f in "$GITOPS_ROOT"/inventory/clusters/*.json; do jq -r .vault "$f"; return; done
  echo nonprod
}
# app_envs FILE: the environments an app runs in on this Vault ("prod" alone on a prod Vault).
app_envs() { if [ "$(vault_tier)" = prod ]; then echo prod; else jq -r '.environments[]' "$1"; fi; }
# app_ns APP ENV: the namespace, as the Helm chart derives it.
app_ns() { if [ "$2" = prod ]; then echo "$1"; else echo "$1-$2"; fi; }
# app_entity APP ENV: the Vault entity name.
app_entity() { if [ "$2" = prod ]; then echo "app-$1"; else echo "app-$1-$2"; fi; }
# subst FILE: print a manifest with ${GIT_URL} and ${GIT_IMAGE} filled in (no envsubst on macOS).
subst() { sed -e "s#\${GIT_URL}#$GIT_URL#g" -e "s#\${GIT_IMAGE}#$GIT_IMAGE#g" "$1"; }
