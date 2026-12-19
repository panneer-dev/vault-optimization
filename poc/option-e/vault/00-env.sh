# Source this file:  . vault/00-env.sh   (then kubectl/helm in your shell go through container exec too)
# Picks the Vault target profile: VAULT_TARGET=local-oss (default) | local-ent | test-ent | external-ent
# Profiles live in config/targets/<name>.env. Variables already set in your shell win over the profile.
export POC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
# kubectl/helm access to the cluster (KUBE_ACCESS=exec by default: run inside the node).
. "$POC_ROOT/lib/kube-access.sh"
export APPS_FILE="$POC_ROOT/apps/apps.txt"   # lines of "<app> <microservice>"
export VAULT_TARGET="${VAULT_TARGET:-local-oss}"
_profile="$POC_ROOT/config/targets/$VAULT_TARGET.env"
[ -f "$_profile" ] || { echo "Unknown VAULT_TARGET $VAULT_TARGET (see config/targets/)" >&2; return 1 2>/dev/null || exit 1; }
while IFS='=' read -r _k _v; do
  [[ "$_k" =~ ^[A-Z_]+$ ]] || continue
  _v="${_v%%#*}"; _v="$(echo "$_v" | sed 's/[[:space:]]*$//')"
  [ -n "${!_k+x}" ] && [ "$_k" != VAULT_TOKEN ] && continue   # shell value wins
  export "$_k=$_v"
done < "$_profile"
# External targets: use the token from `vault login`, never a dev token.
[ "$VAULT_MODE" = external ] && [ "${VAULT_TOKEN:-}" = root ] && unset VAULT_TOKEN
[ -n "${VAULT_NAMESPACE:-}" ] || unset VAULT_NAMESPACE
[ -n "${VAULT_CACERT:-}" ] || unset VAULT_CACERT
export OPTION_D_MOUNT; OPTION_D_MOUNT="$([ "$OPTION_D_METHOD" = jwt ] && echo jwt-k8s-svc || echo kubernetes)"

# MANAGE_VAULT_CONFIG=false (or DRY_RUN=1): print every Vault change instead of making it,
# so the platform team can apply it through their own onboarding. Reads still run.
if [ "$MANAGE_VAULT_CONFIG" = false ] || [ "${DRY_RUN:-0}" = 1 ]; then
  export DRY_RUN=1
  vault() {
    case "$1" in
      write|delete|policy|auth|secrets|audit|kv)
        if [ "$1 $2" = "auth list" ] || [ "$1 $2" = "policy list" ] || [ "$1 $2" = "kv get" ]; then command vault "$@"; return; fi
        case " $* " in *"/login "*) command vault "$@"; return ;; esac   # logins are tests, not changes
        echo "vault $*"; [ "${*: -1}" = "-" ] && sed 's/^/    /'; return 0 ;;
      *) command vault "$@" ;;
    esac
  }
  export -f vault 2>/dev/null || true
fi
unset _k _v _profile
