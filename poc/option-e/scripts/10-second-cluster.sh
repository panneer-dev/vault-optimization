#!/usr/bin/env bash
# Example: a SECOND Kubernetes cluster (location us-west) using the same Vault as the first (us-east),
# on the platform standard: ONE JWT mount per environment that trusts the clusters of every location.
# The same apps (payments = appno1, orders = appno2) run in both locations and in every environment
# (dev, qa, test, perf), and Vault still counts ONE client per app: 2 in total.
# Run after the Option E steps on the first cluster (and scripts/09-multi-env.sh for its qa/test/perf).
#
#   scripts/10-second-cluster.sh check     no cluster 2 yet: can another Apple container VM reach this Vault? (VPN check, ~1 min)
#   scripts/10-second-cluster.sh create    create cluster 2 (Calico) with its own token issuer, install VSO pointed at the first cluster's Vault
#   scripts/10-second-cluster.sh test      add cluster 2's keys to every environment mount, us-west roles and secrets,
#                                          deploy dev/qa/test/perf there, then the combined location x environment check
#   scripts/10-second-cluster.sh clean     remove the apps in cluster 2, its roles, policies and secrets, and its keys from the mounts
#   scripts/10-second-cluster.sh delete    clean, then delete cluster 2
#
# Settings: CLUSTER2_NAME=vso-poc-2  CLUSTER2_WORKERS=0 (control plane only, ~4 GB)  CLUSTER2_DC=us-west
#           CLUSTER2_ISSUER=https://us-west.vso-poc-2.cluster.local  CLUSTER2_ENVS="qa test perf"
#           VAULT_NODEPORT=30820  SERVICES="payments:payments-api orders:orders-api"
#
# How it maps (one entrance per environment, every cluster of every location behind it):
#   - Mounts: jwt-k8s (dev, the base namespaces payments/orders), jwt-k8s-qa, jwt-k8s-test, jwt-k8s-perf.
#     No mount per cluster: each mount holds the public signing keys of BOTH clusters.
#   - Namespaces have the same names in every location (payments, payments-qa, ...), so a login from
#     either cluster resolves to the same alias on the same mount, and so to the same app entity.
#     app-payments keeps one alias per mount: 4 aliases, 1 client, whatever the number of clusters.
#   - Location is enforced by the token issuer: cluster 2 issues tokens as CLUSTER2_ISSUER (set by
#     "create"), cluster 1 keeps its own. Every role is bound to its location's issuer (bound_claims
#     "iss"), so us-east roles (<service>) and us-west roles (<service>-us-west) live side by side on
#     one mount, and each location's policy reads only secret/testorg/<its location>/<env>/<app no>/<service>.
#   - Vault counts an entity once, whichever alias logs in: 2 locations x 4 envs x 2 apps = 2 clients.
# The mounts switch from OIDC discovery to uploaded keys (Vault cannot reach cluster 2's API server).
# Re-run "test" after either cluster is recreated (new keys). "clean" puts cluster 1's discovery back.
# The first cluster's Vault is exposed to cluster 2 as a NodePort on the first cluster's node
# address (Apple container VMs share one network). Only for the in-cluster POC Vault; with
# test-ent / external-ent, cluster 2's VSO uses VAULT_ADDR_IN_CLUSTER like cluster 1.
#
# If cluster 2 cannot reach Vault (for example a VPN client that blocks VM-to-VM traffic), "create"
# still builds cluster 2 but skips VSO, and "test" runs in identity-only mode: Vault never needs to
# reach cluster 2 (its public keys are uploaded), so the script logs in from the Mac with cluster 2's
# service-account tokens and checks the entities and client count. Only the secret sync is skipped.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
. "$ROOT/vault/lib-jwt.sh"   # mount_accessor, configure_jwt_mount
C1="$CLUSTER_NAME"
C2="${CLUSTER2_NAME:-vso-poc-2}"
NODEPORT="${VAULT_NODEPORT:-30820}"
SERVICES="${SERVICES:-payments:payments-api orders:orders-api}"
APPS="$(for s in $SERVICES; do echo "${s%%:*}"; done | sort -u)"
[ "${RUNTIME:-apple}" = apple ] || { echo "This example needs RUNTIME=apple (two Apple container clusters)" >&2; exit 1; }
[ "$C2" != "$C1" ] || { echo "CLUSTER2_NAME must differ from CLUSTER_NAME ($C1)" >&2; exit 1; }

# kubectl / helm against cluster 2. In exec mode the wrappers run in the node named by KUBE_NODE.
k2() { if [ "$KUBE_ACCESS" = exec ]; then KUBE_NODE="$C2" kubectl "$@"; else command kubectl --context "$C2" "$@"; fi; }
h2() { if [ "$KUBE_ACCESS" = exec ]; then KUBE_NODE="$C2" helm "$@"; else command helm --kube-context "$C2" "$@"; fi; }
node_ip() { container inspect "$1" 2>/dev/null | jq -r '.[0].status.networks[0].ipv4Address // empty' | cut -d/ -f1; }

# Address cluster 2's VSO uses for Vault.
vault_addr_c2() {
  if [ "$VAULT_MODE" = local ]; then
    local ip; ip="$(node_ip "$C1")"
    [ -n "$ip" ] || { echo "Cannot find the address of node $C1 (container inspect $C1)" >&2; return 1; }
    echo "http://$ip:$NODEPORT"
  else
    echo "$VAULT_ADDR_IN_CLUSTER"
  fi
}

expose_vault() {   # NodePort for the in-cluster Vault on the first cluster
  [ "$VAULT_MODE" = local ] || return 0
  kubectl apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: vault-nodeport, namespace: vault, labels: {poc.example: second-cluster}}
spec:
  type: NodePort
  selector: {app.kubernetes.io/name: vault, app.kubernetes.io/instance: vault, component: server}
  ports: [{name: http, port: 8200, targetPort: 8200, nodePort: $NODEPORT}]
YAML
}

# reach_check ADDR: a throwaway Apple container VM (busybox, already on the Mac) fetches Vault's health.
# This is the same VM-to-VM path cluster 2's nodes would use.
reach_check() {
  container run --rm busybox:1.36 wget -q -T 10 -O- "$1/v1/sys/health" </dev/null >/dev/null 2>&1
}

cmd_check() {
  require_vault || exit 1
  [ "$VAULT_MODE" = local ] || { echo "VAULT_TARGET=$VAULT_TARGET: cluster 2 uses $VAULT_ADDR_IN_CLUSTER, the same as cluster 1 (no check needed)"; return 0; }
  expose_vault >/dev/null
  local addr; addr="$(vault_addr_c2)"
  container image inspect busybox:1.36 >/dev/null 2>&1 || container image pull busybox:1.36 >/dev/null
  echo "Checking that another VM reaches Vault at $addr (VPN on or off, as you normally work)..."
  if reach_check "$addr"; then
    echo "PASS  a separate VM reaches Vault at $addr: run scripts/10-second-cluster.sh create, then test"
  else
    echo "FAIL  a separate VM cannot reach $addr."
    echo "      Try once with the VPN off. If it passes only then, the VPN client blocks VM-to-VM traffic."
    echo "      You can still run create and test: test then runs identity-only (logins, entity and client"
    echo "      count checked from the Mac; only the secret sync in cluster 2 is skipped)."
    return 1
  fi
}


ISSUER2="${CLUSTER2_ISSUER:-https://${CLUSTER2_DC:-us-west}.$C2.cluster.local}"

# set_issuer: cluster 2 issues service-account tokens with its own issuer (first --service-account-issuer
# flag), still accepting the old one, so Vault can tell the locations apart. kubelet restarts the API server.
set_issuer() {
  local man=/etc/kubernetes/manifests/kube-apiserver.yaml
  if container exec "$C2" grep -q -- "--service-account-issuer=$ISSUER2" "$man" </dev/null 2>/dev/null; then return 0; fi
  echo "== Cluster 2 token issuer: $ISSUER2"
  container exec "$C2" sh -c "cp $man /root/kube-apiserver.yaml.bak && sed -i 's|^\( *\)- --service-account-issuer=|\1- --service-account-issuer=$ISSUER2\n&|' $man" </dev/null
  sleep 20
  local i; for i in $(seq 1 30); do k2 get --raw /readyz >/dev/null 2>&1 && break; sleep 5; done
  [ "$(k2 get --raw /.well-known/openid-configuration 2>/dev/null | jq -r .issuer)" = "$ISSUER2" ] \
    || { echo "!! cluster 2 still reports issuer $(k2 get --raw /.well-known/openid-configuration | jq -r .issuer); location binding will not work (backup: /root/kube-apiserver.yaml.bak in $C2)" >&2; return 1; }
}
cmd_create() {
  require_vault || exit 1
  echo "== Cluster 2: $C2 (${CLUSTER2_WORKERS:-0} worker(s)); cluster 1 ($C1) keeps running"
  CLUSTER_NAME="$C2" KUBE_NODE="$C2" WORKERS="${CLUSTER2_WORKERS:-0}" TUNNEL_PORT="${CLUSTER2_TUNNEL_PORT:-7500}" LOAD_REAL_APPS=false \
    "$ROOT/platform/apple-container/install-cluster.sh" create
  # Control plane only: let it run the apps.
  k2 taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true
  set_issuer

  expose_vault
  local addr; addr="$(vault_addr_c2)"
  echo "== Checking that cluster 2 reaches Vault at $addr"
  if [ "$VAULT_MODE" = local ] && ! container exec "$C2" curl -s --max-time 10 "$addr/v1/sys/health" </dev/null >/dev/null 2>&1; then
    echo "!! Cluster 2's node cannot reach $addr (VPN client blocking VM-to-VM traffic, or macOS older than 26)." >&2
    echo "!! Skipping VSO in cluster 2. scripts/10-second-cluster.sh test will run identity-only." >&2
    echo "Cluster 2 is ready (identity-only). Next: scripts/10-second-cluster.sh test"
    return 0
  fi

  echo "== VSO in cluster 2 (images pulled on the Mac)"
  (
    export CLUSTER_NAME="$C2" KUBE_NODE="$C2"
    relay_start; trap relay_stop EXIT
    command helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null 2>&1 || true
    command helm repo update hashicorp >/dev/null
    "$ROOT/scripts/preload-images.sh" vso apps || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2
    args=(-f "$ROOT/platform/vso-values.yaml" --set defaultVaultConnection.address="$addr")
    if [ "$VAULT_MODE" != local ] && [ -n "${VAULT_CACERT:-}" ]; then
      kubectl create namespace vault-secrets-operator-system --dry-run=client -o yaml | kubectl apply -f -
      kubectl -n vault-secrets-operator-system create secret generic vault-ca \
        --from-file=ca.crt="$VAULT_CACERT" --dry-run=client -o yaml | kubectl apply -f -
      args+=(--set defaultVaultConnection.caCertSecret=vault-ca)
    fi
    helm upgrade --install vault-secrets-operator hashicorp/vault-secrets-operator \
      -n vault-secrets-operator-system --create-namespace ${args[@]+"${args[@]}"}
    kubectl -n vault-secrets-operator-system rollout status deploy --timeout=300s
  )
  echo "Cluster 2 is ready. Next: scripts/10-second-cluster.sh test"
}

DC2="${CLUSTER2_DC:-us-west}"
ENVS2="${CLUSTER2_ENVS:-qa test perf}"
ALL_ENVS2="$KV_ENV $ENVS2"
mount_for()  { if [ "$1" = "$KV_ENV" ]; then echo jwt-k8s; else echo "jwt-k8s-$1"; fi; }   # env -> the environment's mount
ns_for()     { if [ "$2" = "$KV_ENV" ]; then echo "$1"; else echo "$1-$2"; fi; }   # app env -> namespace (same in every location)
role2()      { echo "$1-$DC2"; }            # svc -> cluster 2's role name on the shared mount
policy_for() { echo "$1-$2-$3-$DC2"; }      # app svc env -> cluster 2's policy

# Option E client entities: entities with an alias on an Option E mount (jwt-k8s or jwt-k8s-*, not jwt-k8s-svc).
e_entities() {
  local id
  for id in $(vault list -format=json identity/entity/id 2>/dev/null | jq -r '.[]'); do
    vault read -format=json "identity/entity/id/$id" | jq -r '
      select([.data.aliases[]?.mount_path] | any(test("^jwt-k8s(-[a-z0-9-]+)?/$") and (test("^jwt-k8s-svc/$") | not))) | .data.name'
  done | sort -u
}
app_entity() {
  local id; id="$(vault read -format=json "identity/entity/name/app-$1" 2>/dev/null | jq -r '.data.id // empty')"
  [ -n "$id" ] || { echo "Entity app-$1 not found: run vault/02-option-e-jwt.sh first" >&2; return 1; }
  echo "$id"
}
secret_value() {   # ctx ns secret key -> decoded value ("" if missing)
  local ctx="$1"; shift
  if [ "$ctx" = 2 ]; then k2 -n "$1" get secret "$2" -o json 2>/dev/null
  else kubectl -n "$1" get secret "$2" -o json 2>/dev/null; fi | jq -r --arg k "$3" '.data[$k] // empty' | base64 -d 2>/dev/null || true
}
# pem_args CTX: jwt_validation_pubkeys=<pem> arguments for a cluster's signing keys, NUL-separated.
pem_args() {
  if [ "$1" = 2 ]; then k2 get --raw /openid/v1/jwks; else kubectl get --raw /openid/v1/jwks; fi \
    | python3 -I "$ROOT/vault/jwks-to-pem.py" | awk '/BEGIN/{k=""} {k=k $0 "\n"} /END/{printf "jwt_validation_pubkeys=%s%c", k, 0}'
}
# bind_iss MOUNT ISSUER: add "iss" = ISSUER to every cluster 1 role on MOUNT (all roles not ending in -$DC2).
bind_iss() {
  local m="$1" iss="$2" r
  for r in $(vault list -format=json "auth/$m/role" 2>/dev/null | jq -r '.[]'); do
    case "$r" in *-"$DC2") continue ;; esac
    vault read -format=json "auth/$m/role/$r" | jq --arg iss "$iss" '.data
      | {role_type, bound_audiences, user_claim, user_claim_json_pointer, bound_claims_type, claim_mappings,
         token_policies, token_ttl, token_max_ttl, bound_claims: ((.bound_claims // {}) + {iss: $iss})}
      | with_entries(select(.value != null))' \
      | vault write "auth/$m/role/$r" - >/dev/null
  done
}

render_identity() {   # ns svc: only the namespace and service account (identity-only mode)
  printf 'apiVersion: v1\nkind: Namespace\nmetadata: {name: %s, labels: {poc.cluster: "2"}}\n---\napiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: %s}\n' "$1" "$2" "$1"
}

render() {   # env app svc
  local env="$1" app="$2" svc="$3" ns; ns="$(ns_for "$2" "$1")"
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $ns, labels: {app.kubernetes.io/part-of: $app, poc.cluster: "2", poc.env: $env}}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $svc, namespace: $ns}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: $svc, namespace: $ns, labels: {poc.model: option-e}}
spec:
  method: jwt
  mount: $(mount_for "$env")             # the $env environment's mount, shared by both locations
  jwt: {role: $(role2 "$svc"), serviceAccount: $svc, audiences: ["vault"], tokenExpirationSeconds: 600}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: {name: $svc, namespace: $ns}
spec:
  vaultAuthRef: $svc
  mount: $KV_MOUNT
  type: kv-v2
  path: $(kv_path "$app" "$svc" "$env" "$DC2")
  refreshAfter: 30s
  hmacSecretData: true
  destination: {name: $svc-secrets, create: true}
  rolloutRestartTargets: [{kind: Deployment, name: $svc}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $svc, namespace: $ns, labels: {app.kubernetes.io/part-of: $app, app.kubernetes.io/name: $svc}}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: $svc}}
  template:
    metadata: {labels: {app.kubernetes.io/part-of: $app, app.kubernetes.io/name: $svc}}
    spec:
      serviceAccountName: $svc
      containers:
        - name: app
          image: busybox:1.36
          imagePullPolicy: IfNotPresent
          command: ["sh", "-c", "while true; do echo \"\$(date -u +%FT%TZ) $svc $DC2/$env version=\$SECRET_VERSION\"; sleep 30; done"]
          envFrom: [{secretRef: {name: $svc-secrets}}]
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
}

cmd_test() {
  require_vault || exit 1
  k2 get --raw /readyz >/dev/null 2>&1 || { echo "Cluster 2 ($C2) does not answer: run scripts/10-second-cluster.sh create first" >&2; exit 1; }
  for app in $APPS; do app_entity "$app" >/dev/null; done
  before="$(e_entities | wc -l | tr -d ' ')"
  ISS1="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
  ISS2="$(k2 get --raw /.well-known/openid-configuration | jq -r .issuer)"
  if [ "$ISS1" = "$ISS2" ]; then
    echo "!! Both clusters issue tokens as $ISS1: Vault cannot tell the locations apart. Run: scripts/10-second-cluster.sh create (sets cluster 2's issuer)" >&2
    exit 1
  fi
  local p1=() p2=() pem
  while IFS= read -r -d '' pem; do p1+=("$pem"); done < <(pem_args 1)
  while IFS= read -r -d '' pem; do p2+=("$pem"); done < <(pem_args 2)
  [ "${#p1[@]}" -gt 0 ] && [ "${#p2[@]}" -gt 0 ] || { echo "Could not read both clusters' signing keys" >&2; exit 1; }

  echo "== Vault: one mount per environment, trusting both locations ($KV_DC: $ISS1, $DC2: $ISS2)"
  for env in $ALL_ENVS2; do
    M="$(mount_for "$env")"
    vault auth enable -path="$M" jwt >/dev/null 2>&1 || true
    # Both clusters' keys; no bound_issuer (two issuers): each role checks "iss" instead.
    vault write "auth/$M/config" ${p1[@]+"${p1[@]}"} ${p2[@]+"${p2[@]}"} >/dev/null
    ACC="$(mount_accessor "$M")"
    for app in $APPS; do
      EID="$(app_entity "$app")"; ns="$(ns_for "$app" "$env")"
      if ! vault read -format=json "identity/entity/id/$EID" | jq -e --arg a "$ACC" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
        vault write identity/entity-alias name="$ns" canonical_id="$EID" mount_accessor="$ACC" >/dev/null
      fi
    done
    bind_iss "$M" "$ISS1"
    for s in $SERVICES; do
      app="${s%%:*}"; svc="${s#*:}"; ns="$(ns_for "$app" "$env")"; P="$(policy_for "$app" "$svc" "$env")"
      KP="$KV_MOUNT/$(kv_path "$app" "$svc" "$env" "$DC2")"
      vault kv get "$KP" >/dev/null 2>&1 || \
        vault kv put "$KP" DB_USER="${svc//-/_}_${DC2//-/_}_$env" DB_PASSWORD="$(openssl rand -hex 12)" SECRET_VERSION=1 >/dev/null
      kv_policy "$app" "$svc" "$env" "$DC2" | vault policy write "$P" - >/dev/null
      vault write "auth/$M/role/$(role2 "$svc")" - >/dev/null <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$ns", "/kubernetes.io/serviceaccount/name": "$svc", "iss": "$ISS2"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$P"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON
      echo "  $M: alias $ns -> app-$app; roles $svc ($KV_DC) and $(role2 "$svc") ($DC2 -> $KP)"
    done
  done

  SYNC=1
  [ -n "$(k2 -n vault-secrets-operator-system get deploy -o name 2>/dev/null)" ] || SYNC=0
  if [ "$SYNC" = 1 ]; then
    echo "== Cluster 2: deploy (environments: $ALL_ENVS2)"
    for env in $ALL_ENVS2; do for s in $SERVICES; do render "$env" "${s%%:*}" "${s#*:}"; echo "---"; done; done | k2 apply -f -
    echo "waiting for the secrets to sync in cluster 2..."
    for i in $(seq 1 30); do
      missing=0
      for env in $ALL_ENVS2; do for s in $SERVICES; do
        k2 -n "$(ns_for "${s%%:*}" "$env")" get secret "${s#*:}-secrets" >/dev/null 2>&1 || missing=$((missing+1))
      done; done
      [ "$missing" -eq 0 ] && break
      sleep 10
    done
  else
    echo "== Cluster 2: no VSO (cluster 2 cannot reach Vault), identity-only: namespaces and service accounts"
    for env in $ALL_ENVS2; do for s in $SERVICES; do render_identity "$(ns_for "${s%%:*}" "$env")" "${s#*:}"; echo "---"; done; done | k2 apply -f -
  fi

  echo "== Checks"
  pass=0; fail=0
  ok()  { echo "PASS  $*"; pass=$((pass+1)); }
  bad() { echo "FAIL  $*"; fail=$((fail+1)); }
  MATRIX="$(mktemp)"
  login_row() {   # ctx location env app svc ns mount role
    local ctx="$1" loc="$2" env="$3" app="$4" svc="$5" ns="$6" m="$7" r="$8" t e
    if [ "$ctx" = 2 ]; then t="$(k2 -n "$ns" create token "$svc" --audience vault --duration 10m 2>/dev/null || true)"
    else t="$(kubectl -n "$ns" create token "$svc" --audience vault --duration 10m 2>/dev/null || true)"; fi
    [ -n "$t" ] || return 1
    e="$(vault write -format=json "auth/$m/login" role="$r" jwt="$t" 2>/dev/null | jq -r '.auth.entity_id // empty')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$loc" "$env" "$(app_no "$app")" "$svc" "$m" "${e:-login-failed}" >> "$MATRIX"
    [ -n "$e" ]
  }
  for env in $ALL_ENVS2; do
    M="$(mount_for "$env")"
    for s in $SERVICES; do
      app="${s%%:*}"; svc="${s#*:}"; ns="$(ns_for "$app" "$env")"
      if [ "$SYNC" = 1 ]; then
        k2 -n "$ns" get secret "$svc-secrets" >/dev/null 2>&1 && ok "$DC2/$env: $ns/$svc-secrets synced" \
          || bad "$DC2/$env: $ns/$svc-secrets missing (container exec $C2 kubectl -n $ns describe vaultstaticsecret $svc)"
      fi
      login_row 2 "$DC2" "$env" "$app" "$svc" "$ns" "$M" "$(role2 "$svc")" || true
      if kubectl get namespace "$ns" >/dev/null 2>&1 && vault read "auth/$M/role/$svc" >/dev/null 2>&1; then
        login_row 1 "$KV_DC" "$env" "$app" "$svc" "$ns" "$M" "$svc" || true
      fi
    done
  done
  # Location isolation on the shared mount: issuer-bound roles and per-location policies.
  s1="$(echo "$SERVICES" | awk '{print $1}')"; app="${s1%%:*}"; svc="${s1#*:}"
  T2="$(k2 -n "$app" create token "$svc" --audience vault --duration 10m)"
  if vault write -format=json auth/jwt-k8s/login role="$svc" jwt="$T2" >/dev/null 2>&1; then bad "$DC2 token accepted by the $KV_DC role $svc"
  else ok "$DC2 token refused by the $KV_DC role $svc on the shared mount (issuer bound)"; fi
  if kubectl get namespace "$app" >/dev/null 2>&1; then
    T1="$(kubectl -n "$app" create token "$svc" --audience vault --duration 10m)"
    if vault write -format=json auth/jwt-k8s/login role="$(role2 "$svc")" jwt="$T1" >/dev/null 2>&1; then bad "$KV_DC token accepted by the $DC2 role"
    else ok "$KV_DC token refused by the $DC2 role $(role2 "$svc") (issuer bound)"; fi
  fi
  VT="$(vault write -format=json auth/jwt-k8s/login role="$(role2 "$svc")" jwt="$T2" | jq -r .auth.client_token)"
  EP="$KV_MOUNT/$(kv_path "$app" "$svc" "$KV_ENV" "$KV_DC")"
  if VAULT_TOKEN="$VT" vault kv get "$EP" >/dev/null 2>&1; then bad "$DC2 token can read $EP"
  else ok "$DC2 token cannot read $EP (policy per location)"; fi

  echo
  echo "Logins by location and environment (entity = billable client):"
  { printf 'location\tenv\tapp_no\tservice\tmount\tentity\n'; sort "$MATRIX"; } | awk -F'\t' '{printf "  %-8s %-5s %-7s %-16s %-13s %s\n", $1, $2, $3, $4, $5, $6}'
  # Own variable names: this loop must not overwrite app/svc, which the secret-update check below uses.
  while IFS=$'\t' read -r r_loc r_env r_appno r_svc r_m r_e; do
    r_app="$(awk -v n="$r_appno" '$2==n {print $1; exit}' "$APP_NUMBERS_FILE")"; r_app="${r_app:-$r_appno}"
    [ "$r_e" = "$(app_entity "$r_app")" ] && ok "$r_loc/$r_env $r_svc lands on app-$r_app" || bad "$r_loc/$r_env $r_svc landed on $r_e, not app-$r_app"
  done < "$MATRIX"
  n_logins="$(wc -l < "$MATRIX" | tr -d ' ')"
  n_locs="$(cut -f1 "$MATRIX" | sort -u | wc -l | tr -d ' ')"; n_envs="$(cut -f2 "$MATRIX" | sort -u | wc -l | tr -d ' ')"
  n_mounts="$(cut -f5 "$MATRIX" | sort -u | wc -l | tr -d ' ')"
  n_clients="$(cut -f6 "$MATRIX" | grep -v login-failed | sort -u | wc -l | tr -d ' ')"
  n_apps="$(echo "$APPS" | wc -w | tr -d ' ')"
  echo
  echo "Combined: $n_logins logins, $n_locs location(s) x $n_envs environment(s), $n_mounts mount(s) -> $n_clients distinct entities (apps: $n_apps)"
  [ "$n_clients" = "$n_apps" ] && ok "$n_locs locations x $n_envs environments = $n_apps clients (one per application)" \
    || bad "expected $n_apps clients, saw $n_clients distinct entities"
  [ "$n_locs" -ge 2 ] || echo "NOTE  only $n_locs location logged in; deploy cluster 1's apps (step 3) for the full picture"
  [ "$n_envs" -ge 4 ] || echo "NOTE  only $n_envs environment(s); run scripts/09-multi-env.sh on cluster 1 for qa/test/perf there too"
  rm -f "$MATRIX"

  if [ "$SYNC" = 1 ]; then
    app="${s1%%:*}"; svc="${s1#*:}"   # the first service again (payments-api)
    KP2="$KV_MOUNT/$(kv_path "$app" "$svc" "$KV_ENV" "$DC2")"; v="c2-$(date +%s)"
    vault kv patch "$KP2" SECRET_VERSION="$v" >/dev/null
    for i in $(seq 1 12); do [ "$(secret_value 2 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] && break; sleep 10; done
    [ "$(secret_value 2 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] && ok "update of $KP2 reached cluster 2" || bad "$KP2 update did not reach cluster 2 in 2 minutes"
    [ "$(secret_value 1 "$app" "$svc-secrets" SECRET_VERSION)" != "$v" ] && ok "cluster 1 ($KV_DC) keeps its own secret" || bad "cluster 1 picked up the $DC2 value"
  fi

  echo
  echo "Aliases per application entity (one per environment mount, shared by both locations):"
  for app in $APPS; do
    EID="$(app_entity "$app")"; echo "  app-$app = $(app_no "$app") ($EID)"
    vault read -format=json "identity/entity/id/$EID" | jq -r '.data.aliases[] | "      \(.mount_path)  \(.name)"' | sort
  done
  after="$(e_entities | wc -l | tr -d ' ')"
  [ "$after" = "$before" ] && ok "no new entity for cluster 2: still $after Option E client(s)" || bad "Option E client entities $before -> $after"
  echo
  echo "Result: $pass passed, $fail failed. Report: scripts/04-license-report.sh (every alias of an app shares its client_id)"
  [ "$fail" -eq 0 ]
}

cmd_clean() {
  for env in $ALL_ENVS2; do
    M="$(mount_for "$env")"
    for app in $APPS; do k2 delete namespace "$(ns_for "$app" "$env")" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
    for s in $SERVICES; do
      app="${s%%:*}"; svc="${s#*:}"
      vault delete "auth/$M/role/$(role2 "$svc")" >/dev/null 2>&1 || true
      vault policy delete "$(policy_for "$app" "$svc" "$env")" >/dev/null 2>&1 || true
      vault kv metadata delete "$KV_MOUNT/$(kv_path "$app" "$svc" "$env" "$DC2")" >/dev/null 2>&1 || true
    done
    # Back to cluster 1 only (OIDC discovery or its own keys, as JWT_KEYS says). us-east roles keep "iss".
    if vault auth list -format=json 2>/dev/null | jq -e --arg m "$M/" 'has($m)' >/dev/null; then configure_jwt_mount "$M" >/dev/null || true; fi
  done
  if [ "$VAULT_MODE" = local ]; then kubectl -n vault delete service vault-nodeport --ignore-not-found >/dev/null 2>&1 || true; fi
  echo "Second-cluster example removed from Vault and cluster 2"
}

case "${1:-}" in
  check)  cmd_check ;;
  create) cmd_create ;;
  test)   cmd_test ;;
  clean)  cmd_clean ;;
  delete) cmd_clean; CLUSTER_NAME="$C2" KUBE_NODE="$C2" TUNNEL_PORT="${CLUSTER2_TUNNEL_PORT:-7500}" "$ROOT/platform/apple-container/install-cluster.sh" delete ;;
  *) awk 'NR>1 && /^#/ {print; next} NR>1 {exit}' "$0"; exit 1 ;;
esac
