#!/usr/bin/env bash
# Example: a SECOND Kubernetes cluster using the same Vault. The same apps (payments, orders) run in
# both clusters, and Vault still counts ONE client per app (2 in total).
# Run after the Option E steps (vault/02-option-e-jwt.sh) on the first cluster.
#
#   scripts/10-second-cluster.sh check     no cluster 2 yet: can another Apple container VM reach this Vault? (VPN check, ~1 min)
#   scripts/10-second-cluster.sh create    create cluster 2 (Calico), install VSO pointing at the first cluster's Vault
#   scripts/10-second-cluster.sh test      Vault mount for cluster 2, deploy the apps there, run the checks
#   scripts/10-second-cluster.sh clean     remove the apps in cluster 2, its Vault mount and the Vault NodePort
#   scripts/10-second-cluster.sh delete    clean, then delete cluster 2
#
# Settings: CLUSTER2_NAME=vso-poc-2  CLUSTER2_WORKERS=0 (control plane only, ~4 GB)  CLUSTER2_MOUNT=jwt-k8s-c2
#           VAULT_NODEPORT=30820  SERVICES="payments:payments-api orders:orders-api"
#
# How it maps (the multi-region shape: every cluster points at the central Vault):
#   - Cluster 2 has its own service-account signing keys, so it gets its own JWT mount (jwt-k8s-c2)
#     configured with cluster 2's public keys. Vault cannot reach cluster 2's API server, so the keys
#     are uploaded (JWT_KEYS=pubkeys style). Re-run "test" after cluster 2 is recreated.
#   - The app entity gets one alias per cluster mount: app-payments has "payments" on jwt-k8s
#     (cluster 1) and "payments" on jwt-k8s-c2 (cluster 2). Same namespace names in every cluster.
#   - Roles on jwt-k8s-c2 reuse the SAME per-microservice policies (payments-payments-api, ...), so a
#     service reads the same secret in both clusters.
#   - Vault counts an entity once, whichever alias logs in: 2 clusters x 2 apps = 2 clients.
# The first cluster's Vault is exposed to cluster 2 as a NodePort on the first cluster's node
# address (Apple container VMs share one network). Only for the in-cluster POC Vault; with
# test-ent / external-ent, cluster 2's VSO uses VAULT_ADDR_IN_CLUSTER like cluster 1.
#
# If cluster 2 cannot reach Vault (for example a VPN client that blocks VM-to-VM traffic), "create"
# still builds cluster 2 but skips VSO, and "test" runs in identity-only mode: Vault never needs to
# reach cluster 2 (its public keys are uploaded), so the script logs in from the Mac with cluster 2's
# service-account tokens and checks the entity and client count. Only the secret sync is skipped.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/vault/00-env.sh"
C1="$CLUSTER_NAME"
C2="${CLUSTER2_NAME:-vso-poc-2}"
MOUNT2="${CLUSTER2_MOUNT:-jwt-k8s-c2}"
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

cmd_create() {
  require_vault || exit 1
  echo "== Cluster 2: $C2 (${CLUSTER2_WORKERS:-0} worker(s)); cluster 1 ($C1) keeps running"
  CLUSTER_NAME="$C2" KUBE_NODE="$C2" WORKERS="${CLUSTER2_WORKERS:-0}" TUNNEL_PORT="${CLUSTER2_TUNNEL_PORT:-7500}" \
    "$ROOT/platform/apple-container/install-cluster.sh" create
  # Control plane only: let it run the apps.
  k2 taint nodes --all node-role.kubernetes.io/control-plane- >/dev/null 2>&1 || true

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

# Option E client entities: entities with an alias on an Option E mount (jwt-k8s or jwt-k8s-*, not jwt-k8s-svc).
e_entities() {
  local id
  for id in $(vault list -format=json identity/entity/id 2>/dev/null | jq -r '.[]'); do
    vault read -format=json "identity/entity/id/$id" | jq -r '
      select([.data.aliases[]?.mount_path] | any(test("^jwt-k8s(-[a-z0-9]+)?/$") and (test("^jwt-k8s-svc/$") | not))) | .data.name'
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

render_identity() {   # app svc: only the namespace and service account (identity-only mode)
  printf 'apiVersion: v1\nkind: Namespace\nmetadata: {name: %s, labels: {poc.cluster: "2"}}\n---\napiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: %s}\n' "$1" "$2" "$1"
}

render() {   # app svc
  local app="$1" svc="$2"
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata: {name: $app, labels: {app.kubernetes.io/part-of: $app, poc.cluster: "2"}}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $svc, namespace: $app}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultAuth
metadata: {name: $svc, namespace: $app, labels: {poc.model: option-e}}
spec:
  method: jwt
  mount: $MOUNT2                 # cluster 2's JWT mount
  jwt: {role: $svc, serviceAccount: $svc, audiences: ["vault"], tokenExpirationSeconds: 600}
---
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: {name: $svc, namespace: $app}
spec:
  vaultAuthRef: $svc
  mount: kv
  type: kv-v2
  path: poc/$app/$svc              # the same secret as in cluster 1
  refreshAfter: 30s
  hmacSecretData: true
  destination: {name: $svc-secrets, create: true}
  rolloutRestartTargets: [{kind: Deployment, name: $svc}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $svc, namespace: $app, labels: {app.kubernetes.io/part-of: $app, app.kubernetes.io/name: $svc}}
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
          command: ["sh", "-c", "while true; do echo \"\$(date -u +%FT%TZ) $svc cluster=2 version=\$SECRET_VERSION\"; sleep 30; done"]
          envFrom: [{secretRef: {name: $svc-secrets}}]
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
}

cmd_test() {
  require_vault || exit 1
  k2 get --raw /readyz >/dev/null 2>&1 || { echo "Cluster 2 ($C2) does not answer: run scripts/10-second-cluster.sh create first" >&2; exit 1; }
  for app in $APPS; do app_entity "$app" >/dev/null; done
  before="$(e_entities | wc -l | tr -d ' ')"

  echo "== Vault: mount $MOUNT2 with cluster 2's signing keys"
  local issuer pems=() pem
  issuer="$(k2 get --raw /.well-known/openid-configuration | jq -r .issuer)"
  while IFS= read -r -d '' pem; do pems+=("jwt_validation_pubkeys=$pem"); done < <(
    k2 get --raw /openid/v1/jwks | python3 -I "$ROOT/vault/jwks-to-pem.py" \
      | awk '/BEGIN/{k=""} {k=k $0 "\n"} /END/{printf "%s%c", k, 0}')
  [ "${#pems[@]}" -gt 0 ] || { echo "No signing keys found in cluster 2's JWKS" >&2; exit 1; }
  vault auth enable -path="$MOUNT2" jwt >/dev/null 2>&1 || true
  vault write "auth/$MOUNT2/config" ${pems[@]+"${pems[@]}"} bound_issuer="$issuer" >/dev/null
  ACC2="$(mount_accessor "$MOUNT2")"

  echo "== Vault: alias per app on $MOUNT2, role per microservice (same policies as cluster 1)"
  for app in $APPS; do
    EID="$(app_entity "$app")"
    if ! vault read -format=json "identity/entity/id/$EID" | jq -e --arg a "$ACC2" '.data.aliases[]? | select(.mount_accessor==$a)' >/dev/null; then
      vault write identity/entity-alias name="$app" canonical_id="$EID" mount_accessor="$ACC2" >/dev/null
    fi
    echo "  $MOUNT2: alias $app -> app-$app"
  done
  for s in $SERVICES; do
    app="${s%%:*}"; svc="${s#*:}"
    vault policy read "$app-$svc" >/dev/null 2>&1 || { echo "Policy $app-$svc not found: run vault/01-base.sh first" >&2; exit 1; }
    vault write "auth/$MOUNT2/role/$svc" - >/dev/null <<JSON
{
  "role_type": "jwt", "bound_audiences": ["vault"],
  "user_claim": "/kubernetes.io/namespace", "user_claim_json_pointer": true,
  "bound_claims_type": "string",
  "bound_claims": {"/kubernetes.io/namespace": "$app", "/kubernetes.io/serviceaccount/name": "$svc"},
  "claim_mappings": {"/kubernetes.io/serviceaccount/name": "service_account", "/kubernetes.io/namespace": "app_namespace"},
  "token_policies": ["$app-$svc"], "token_ttl": "1h", "token_max_ttl": "4h"
}
JSON
    echo "  $MOUNT2: role $svc -> policy $app-$svc"
  done

  SYNC=1
  k2 -n vault-secrets-operator-system get deploy >/dev/null 2>&1 && [ -n "$(k2 -n vault-secrets-operator-system get deploy -o name 2>/dev/null)" ] || SYNC=0
  if [ "$SYNC" = 1 ]; then
    echo "== Cluster 2: deploy"
    for s in $SERVICES; do render "${s%%:*}" "${s#*:}"; echo "---"; done | k2 apply -f -
  else
    echo "== Cluster 2: no VSO (cluster 2 cannot reach Vault), identity-only: namespaces and service accounts"
    for s in $SERVICES; do render_identity "${s%%:*}" "${s#*:}"; echo "---"; done | k2 apply -f -
  fi
  if [ "$SYNC" = 1 ]; then
    echo "waiting for the secrets to sync in cluster 2..."
    for i in $(seq 1 24); do
      missing=0
      for s in $SERVICES; do k2 -n "${s%%:*}" get secret "${s#*:}-secrets" >/dev/null 2>&1 || missing=$((missing+1)); done
      [ "$missing" -eq 0 ] && break
      sleep 10
    done
  fi

  echo "== Checks"
  pass=0; fail=0
  ok()  { echo "PASS  $*"; pass=$((pass+1)); }
  bad() { echo "FAIL  $*"; fail=$((fail+1)); }
  for s in $SERVICES; do
    app="${s%%:*}"; svc="${s#*:}"; EID="$(app_entity "$app")"
    if [ "$SYNC" = 0 ]; then echo "SKIP  cluster 2: secret sync (identity-only)"
    else k2 -n "$app" get secret "$svc-secrets" >/dev/null 2>&1 && ok "cluster 2: $app/$svc-secrets synced" \
      || bad "cluster 2: $app/$svc-secrets missing (container exec $C2 kubectl -n $app describe vaultstaticsecret $svc)"; fi
    T2="$(k2 -n "$app" create token "$svc" --audience vault --duration 10m)"
    L2="$(vault write -format=json "auth/$MOUNT2/login" role="$svc" jwt="$T2" 2>/dev/null | jq -r '.auth.entity_id // empty')"
    [ "$L2" = "$EID" ] && ok "cluster 2: $svc lands on app-$app" || bad "cluster 2: $svc landed on '${L2:-login failed}', not app-$app ($EID)"
    T1="$(kubectl -n "$app" create token "$svc" --audience vault --duration 10m 2>/dev/null || true)"
    if [ -n "$T1" ]; then
      L1="$(vault write -format=json auth/jwt-k8s/login role="$svc" jwt="$T1" 2>/dev/null | jq -r '.auth.entity_id // empty')"
      [ "$L1" = "$EID" ] && ok "cluster 1: $svc lands on the same entity app-$app" || bad "cluster 1: $svc landed on '${L1:-login failed}'"
    else
      echo "SKIP  cluster 1: $app/$svc not deployed (scripts/02-deploy-apps.sh option-e)"
    fi
    if vault write -format=json auth/jwt-k8s/login role="$svc" jwt="$T2" >/dev/null 2>&1; then
      bad "cluster 2's token accepted on cluster 1's mount"
    else ok "cluster 2's token refused on cluster 1's mount (different signing keys)"; fi
  done

  # One secret update reaches both clusters.
  s1="$(echo "$SERVICES" | awk '{print $1}')"; app="${s1%%:*}"; svc="${s1#*:}"
  if [ "$SYNC" = 1 ] && kubectl -n "$app" get secret "$svc-secrets" >/dev/null 2>&1; then
    v="c2-$(date +%s)"
    vault kv patch "kv/poc/$app/$svc" SECRET_VERSION="$v" >/dev/null
    for i in $(seq 1 12); do
      [ "$(secret_value 1 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] && [ "$(secret_value 2 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] && break
      sleep 10
    done
    [ "$(secret_value 1 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] && [ "$(secret_value 2 "$app" "$svc-secrets" SECRET_VERSION)" = "$v" ] \
      && ok "one update of kv/poc/$app/$svc reached both clusters" || bad "kv/poc/$app/$svc update did not reach both clusters in 2 minutes"
  fi

  echo
  echo "Aliases per application entity (one per cluster mount):"
  for app in $APPS; do
    EID="$(app_entity "$app")"; echo "  app-$app ($EID)"
    vault read -format=json "identity/entity/id/$EID" | jq -r '.data.aliases[] | "      \(.mount_path)  \(.name)"' | sort
  done
  after="$(e_entities | wc -l | tr -d ' ')"
  echo
  [ "$after" = "$before" ] && ok "2 clusters, still $after Option E client(s): no new entity for cluster 2" \
    || bad "Option E client entities $before -> $after"
  echo
  echo "Result: $pass passed, $fail failed. Report: scripts/04-license-report.sh (jwt-k8s and $MOUNT2 rows share each app's client_id)"
  [ "$fail" -eq 0 ]
}

cmd_clean() {
  for app in $APPS; do k2 delete namespace "$app" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  vault auth disable "$MOUNT2" >/dev/null 2>&1 || true    # also removes its roles and the aliases on it
  [ "$VAULT_MODE" = local ] && kubectl -n vault delete service vault-nodeport --ignore-not-found >/dev/null 2>&1 || true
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
