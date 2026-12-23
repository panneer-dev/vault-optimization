# Source this file:  . vault/00-env.sh   (then kubectl/helm in your shell go through container exec too)
# Picks the Vault target profile: VAULT_TARGET=local-oss (default) | local-ent | test-ent | external-ent
# Profiles live in config/targets/<name>.env. Variables already set in your shell win over the profile.
# Never fail silently: name the command and line that stopped a script.
trap 'echo "xx stopped (exit $?) at ${BASH_SOURCE[0]:-}:${LINENO}: ${BASH_COMMAND}" >&2' ERR
export POC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
# kubectl/helm access to the cluster (KUBE_ACCESS=exec by default: run inside the node).
. "$POC_ROOT/lib/kube-access.sh"
export APPS_FILE="${POC_APPS_FILE:-$POC_ROOT/apps/apps.txt}"   # lines of "<app> <microservice>"; scripts/12-real-apps.sh sets POC_APPS_FILE

# KV layout: <KV_MOUNT>/<org>/<datacenter>/<environment>/<application number>/<service>
#   e.g. secret/testorg/us-east/dev/appno1/payments-api. The environment comes before the application.
#   KV_LEAF=service (default): one path per microservice, so each policy reads only its own path.
#   KV_LEAF=app:               the path ends at the application number, one secret per application
#                              shared by its microservices (each still has its own role and policy,
#                              but they all read the same secret).
# Path depth does not change the Vault client count: clients are counted per entity (per app).
# Application numbers: apps/app-numbers.txt ("<app> <number>"); an app not listed uses its name.
export KV_MOUNT="${KV_MOUNT:-secret}" KV_ORG="${KV_ORG:-testorg}" KV_DC="${KV_DC:-us-east}" KV_ENV="${KV_ENV:-dev}" KV_LEAF="${KV_LEAF:-service}"
export APP_NUMBERS_FILE="$POC_ROOT/apps/app-numbers.txt"
app_no() { awk -v a="$1" '$1==a {print $2; f=1; exit} END {if (!f) print a}' "$APP_NUMBERS_FILE" 2>/dev/null || echo "$1"; }
# kv_path APP SVC [ENV] [DC]: the secret's path under KV_MOUNT (no data/ prefix).
kv_path() {
  local p="$KV_ORG/${4:-$KV_DC}/${3:-$KV_ENV}/$(app_no "$1")"
  if [ "$KV_LEAF" = service ]; then p="$p/$2"; fi
  echo "$p"
}
# kv_policy APP SVC [ENV] [DC]: HCL that reads exactly that path.
kv_policy() {
  local p; p="$(kv_path "$@")"
  printf 'path "%s/data/%s" { capabilities = ["read"] }\npath "%s/metadata/%s" { capabilities = ["read"] }\n' "$KV_MOUNT" "$p" "$KV_MOUNT" "$p"
}
# render_app APP FILE: an app manifest with ${KV_MOUNT} and ${KV_PATH} filled in. The service is the
# file name without its 0N- prefix (apps/<app>/0N-<service>.yaml).
render_app() {
  local svc; svc="$(basename "$2" .yaml)"; svc="${svc#0[0-9]-}"
  KV_PATH="$(kv_path "$1" "$svc")" perl -pe 's/\$\{(KV_MOUNT|KV_PATH)\}/$ENV{$1}/g' "$2"
}
export -f app_no kv_path kv_policy render_app 2>/dev/null || true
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

# Vault CLI: the Mac's `vault` if installed (brew tap hashicorp/tap && brew install hashicorp/tap/vault),
# otherwise, for a Vault in the cluster, the same CLI inside the vault-0 pod through kubectl exec.
# stdin goes to the pod only when the last argument is "-" (policy/role JSON from a heredoc).
_vault_cli() {
  if [ "${VAULT_CLI:-}" = mac ]; then command vault "$@"; return; fi
  local ns_env=(); [ -n "${VAULT_NAMESPACE:-}" ] && ns_env=(VAULT_NAMESPACE="$VAULT_NAMESPACE")
  if [ "${*: -1}" = "-" ]; then
    kubectl -n vault exec -i vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="${VAULT_TOKEN:-}" ${ns_env[@]+"${ns_env[@]}"} vault "$@"
  else
    kubectl -n vault exec vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN="${VAULT_TOKEN:-}" ${ns_env[@]+"${ns_env[@]}"} vault "$@" </dev/null
  fi
}
# type -P finds only a real binary: a script started from another one inherits the exported vault()
# function below, and must not mistake it for the Mac CLI.
if type -P vault >/dev/null 2>&1; then
  export VAULT_CLI=mac
elif [ "$VAULT_MODE" = local ]; then
  export VAULT_CLI=pod
  [ -n "${_VAULT_CLI_NOTE:-}" ] || { echo "Note: no vault CLI on the Mac, running it inside vault-0 (install: brew tap hashicorp/tap && brew install hashicorp/tap/vault)" >&2; export _VAULT_CLI_NOTE=1; }
  vault() { _vault_cli "$@"; }
  export -f vault _vault_cli 2>/dev/null || true
else
  echo "The vault CLI is needed for VAULT_TARGET=$VAULT_TARGET: brew tap hashicorp/tap && brew install hashicorp/tap/vault" >&2
  return 1 2>/dev/null || exit 1
fi

# MANAGE_VAULT_CONFIG=false (or DRY_RUN=1): print every Vault change instead of making it,
# so the platform team can apply it through their own onboarding. Reads still run.
if [ "$MANAGE_VAULT_CONFIG" = false ] || [ "${DRY_RUN:-0}" = 1 ]; then
  export DRY_RUN=1
  vault() {
    case "$1" in
      write|delete|policy|auth|secrets|audit|kv)
        if [ "$1 $2" = "auth list" ] || [ "$1 $2" = "policy list" ] || [ "$1 $2" = "kv get" ]; then _vault_cli "$@"; return; fi
        case " $* " in *"/login "*) _vault_cli "$@"; return ;; esac   # logins are tests, not changes
        echo "vault $*"; [ "${*: -1}" = "-" ] && sed 's/^/    /'; return 0 ;;
      *) _vault_cli "$@" ;;
    esac
  }
  export -f vault 2>/dev/null || true
fi
unset _k _v _profile

# require_vault: stop early, with the next step to run, when the POC Vault is not reachable.
require_vault() {
  if [ "$VAULT_MODE" = local ]; then
    kubectl -n vault get pod vault-0 >/dev/null 2>&1 || {
      echo "Vault is not installed in the cluster (no pod vault-0 in namespace vault). Run scripts/01-create-lab.sh first." >&2
      return 1; }
    kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=120s >/dev/null 2>&1 || {
      echo "Pod vault-0 is not Ready. Check: kubectl -n vault describe pod vault-0" >&2; return 1; }
  fi
  local out rc=0; out="$(vault status 2>&1)" || rc=$?
  [ "$rc" = 0 ] || {
    echo "$out" | tail -5 >&2
    if [ "$VAULT_CLI" = mac ]; then
      echo "Vault does not answer at $VAULT_ADDR. Restart the forward: scripts/forward.sh vault vault 8200" >&2
    else
      echo "Vault does not answer (vault status failed)." >&2
    fi
    return 1; }
}
