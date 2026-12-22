# Sourced by every poc/gitops script. Reuses the Option E POC's environment: VAULT_TARGET profiles,
# kubectl/helm through `container exec`, the vault CLI (Mac or vault-0 pod), DRY_RUN, offline images.
GITOPS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPTION_E="$GITOPS_ROOT/../option-e"
[ -f "$OPTION_E/vault/00-env.sh" ] || { echo "Expected the Option E POC next to this folder: $OPTION_E" >&2; return 1 2>/dev/null || exit 1; }
. "$OPTION_E/vault/00-env.sh"
. "$OPTION_E/vault/lib-jwt.sh"
command -v jq >/dev/null || { echo "jq is needed on the Mac (brew install jq)" >&2; return 1 2>/dev/null || exit 1; }

export GITOPS_MOUNT="${GITOPS_MOUNT:-jwt-gitops}"        # prod mount; non-prod has one per environment, jwt-gitops-<env>
export GITOPS_KV_MOUNT="${GITOPS_KV_MOUNT:-$KV_MOUNT}"   # KV v2 mount, the POC's (secret)
export GITOPS_ORG="${GITOPS_ORG:-$KV_ORG}"               # secrets at secret/<org>/<location>/<env>/<app number>/<service>, as in the POC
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
# app_entity APP: the Vault entity name. One per app on each Vault: every environment's login is an
# alias on it, so dev, qa, test and perf together are one client.
app_entity() { echo "app-$1"; }
# env_mount ENV: the JWT mount an environment logs in through. Prod: one shared mount. Non-prod: one
# per environment, because an entity can hold only one alias per mount (Vault docs, "Identity").
env_mount() { if [ "$1" = prod ]; then echo "$GITOPS_MOUNT"; else echo "$GITOPS_MOUNT-$1"; fi; }
# vault_role LOCATION NAMESPACE SERVICE: one role per microservice per location and environment.
vault_role() { echo "$1-$2-$3"; }
# gitops_kv_path LOCATION ENV APP_FILE SERVICE: the secret's path under the KV mount, the same layout
# as the POC's kv_path: <org>/<location>/<env>/<app number>/<service>. One secret per microservice.
gitops_kv_path() { echo "$GITOPS_ORG/$1/$2/$(jq -r '.number // .app' "$3")/$4"; }
# tier_clusters: the cluster files on this Vault's tier.
tier_clusters() { local f t; t="$(vault_tier)"; for f in "$GITOPS_ROOT"/inventory/clusters/*.json; do [ "$(jq -r .vault "$f")" = "$t" ] && echo "$f"; done; return 0; }
# tier_locations: the locations (us-east, us-west, ...) that have clusters on this Vault.
tier_locations() { local f; for f in $(tier_clusters); do jq -r .location "$f"; done | sort -u; }
# location_issuers LOCATION: the service-account token issuers of that location's clusters, one per
# line. A cluster file with no "issuer" is the cluster kubectl reaches (the lab), read from discovery.
location_issuers() {
  local f i
  for f in $(tier_clusters); do
    [ "$(jq -r .location "$f")" = "$1" ] || continue
    i="$(jq -r '.issuer // empty' "$f")"
    [ -n "$i" ] || i="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
    echo "$i"
  done
}
# lab_location: the location of the in-cluster (lab) cluster.
lab_location() { local f; for f in $(tier_clusters); do [ "$(jq -r .server "$f")" = https://kubernetes.default.svc ] && { jq -r .location "$f"; return; }; done; echo us-east; }
# subst FILE: print a manifest with ${GIT_URL} and ${GIT_IMAGE} filled in (no envsubst on macOS).
subst() { sed -e "s#\${GIT_URL}#$GIT_URL#g" -e "s#\${GIT_IMAGE}#$GIT_IMAGE#g" "$1"; }
