#!/usr/bin/env bash
# Laptop POC cluster on Apple container (macOS, Apple silicon) with Calico CNI.
# Follows the local dev project (panneer-dev/vks-mac-localdev, vksctl localcluster):
#   - Apple container's own cluster command (kubeadm on kindest/node, one VM per node), --cni NONE
#   - Calico via tigera-operator, VXLAN, BGP off
#   - API access through `container exec` + socat tunnel when the network path is blocked (VPN)
#
# Usage:
#   install-cluster.sh kernel                 set a node kernel with VXLAN (once per Mac)
#   install-cluster.sh create                 create the cluster, install Calico and local storage, and load
#                                             the Gitea and Keycloak images (LOAD_REAL_APPS=false skips them)
#   install-cluster.sh storage                add local storage and those images to an existing cluster
#   install-cluster.sh tunnel [--stop]        (re)start the container exec tunnel to the API server
#   install-cluster.sh images --all           pull every POC image on the Mac and load it into the nodes
#   install-cluster.sh images [--watch]       relay images that pods are stuck on (safety net)
#   install-cluster.sh load-image IMG         pull IMG on the Mac and import it into every node
#   install-cluster.sh exists                 exit 0 if the cluster is there
#   install-cluster.sh delete                 delete the cluster, its context and the tunnel
#
# Settings (env): KUBE_ACCESS=exec|tunnel|direct (default exec, see lib/kube-access.sh) CLUSTER_NAME=vso-poc WORKERS=1 NODE_IMAGE=kindest/node:v1.34.11 NODE_CPUS=4
#   CP_MEMORY=4g WORKER_MEMORY=4g CALICO_VERSION=v3.31.6 API_TUNNEL=auto|always|never
# Needs: container (>= 1.7.1), kubectl, helm, jq, curl, socat (brew install socat) for the tunnel.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# KUBE_ACCESS=exec (default): kubectl and helm run inside the control-plane node via container exec.
. "$HERE/../../lib/kube-access.sh"
CLUSTER_NAME="${CLUSTER_NAME:-vso-poc}"
WORKERS="${WORKERS:-1}"
NODE_IMAGE="${NODE_IMAGE:-kindest/node:v1.34.11}"
NODE_CPUS="${NODE_CPUS:-4}"
CP_MEMORY="${CP_MEMORY:-4g}"
WORKER_MEMORY="${WORKER_MEMORY:-4g}"
CALICO_REPO="${CALICO_REPO:-https://docs.tigera.io/calico/charts}"
CALICO_VERSION="${CALICO_VERSION:-v3.31.6}"
APPLE_CONTAINER_MIN="${APPLE_CONTAINER_MIN:-1.7.1}"
API_TUNNEL="${API_TUNNEL:-auto}"
SHARED_IMAGE_STORE="${SHARED_IMAGE_STORE:-true}"   # nodes pull images through the Mac (no node egress needed)
TUNNEL_PORT="${TUNNEL_PORT:-7499}"
RUN_DIR="${RUN_DIR:-$HOME/.vso-poc/run}"
# Node kernel with VXLAN for Calico: the Kata Containers static kernel the local dev project pins.
NODE_KERNEL_TAR="${NODE_KERNEL_TAR:-https://github.com/kata-containers/kata-containers/releases/download/4.3.1/kata-static-4.3.1-arm64.tar.zst}"
NODE_KERNEL_SHA256="${NODE_KERNEL_SHA256:-2c5bf7cde334ad5307d482f45cceda496f91c9b6b96f5278c47f4f4eac1bbae6}"
NODE_KERNEL="${NODE_KERNEL:-opt/kata/share/kata-containers/vmlinux-6.18.56-208-debug}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "$1 is required (brew install ${2:-$1})"; }
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
k() { kubectl --context "$CLUSTER_NAME" "$@"; }

# Apple container's cluster command: `container cluster` (current) or `container k8s` (older).
cluster_cmd() {
  if container cluster --help >/dev/null 2>&1; then container cluster "$@"
  elif container k8s --help >/dev/null 2>&1; then container k8s "$@"
  else die "This Apple container has no cluster command; update Apple container"; fi
}

ensure_system() {
  need container "apple/container from github.com/apple/container/releases"
  local cv; cv="$(container --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
  ver_ge "${cv:-0}" "$APPLE_CONTAINER_MIN" || die "Apple container ${cv:-unknown} is older than $APPLE_CONTAINER_MIN"
  container system status >/dev/null 2>&1 || { log "Starting Apple container services"; container system start; }
}

cmd_kernel() {
  ensure_system
  local dir="$HOME/.vso-poc/kernels" file
  mkdir -p "$dir"; file="$dir/$(basename "$NODE_KERNEL_TAR")"
  if [ ! -f "$file" ] || [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" != "$NODE_KERNEL_SHA256" ]; then
    log "Downloading node kernel archive (about 650 MB, once)"
    curl -fSL --retry 3 -o "$file.part" "$NODE_KERNEL_TAR" && mv "$file.part" "$file"
    [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$NODE_KERNEL_SHA256" ] || { rm -f "$file"; die "Kernel archive checksum mismatch"; }
  fi
  log "Setting the Apple container default kernel to $NODE_KERNEL"
  container system kernel set --tar "$file" --binary "$NODE_KERNEL" --arch arm64 --force
}

# --- API access ---------------------------------------------------------------
node_ip() { container inspect "$CLUSTER_NAME" 2>/dev/null | jq -r '.[0].status.networks[0].ipv4Address // empty' | cut -d/ -f1 || true; }
kube_cluster() { command kubectl config view -o jsonpath="{.contexts[?(@.name==\"$CLUSTER_NAME\")].context.cluster}"; }

# A corporate VPN can own the route to Apple container's VM subnet (utun interface).
vpn_blocks() {
  local ip ifc; ip="$(node_ip)"; [ -n "$ip" ] || return 1
  ifc="$(route -n get "$ip" 2>/dev/null | awk '/interface:/ {print $2}')"
  [[ "$ifc" == utun* ]]
}

tunnel_stop() {
  local pidf="$RUN_DIR/api-$CLUSTER_NAME.pid"
  [ -f "$pidf" ] && kill "$(cat "$pidf")" >/dev/null 2>&1 || true
  rm -f "$pidf" "$RUN_DIR/api-$CLUSTER_NAME.sh"
}

# socat listens on 127.0.0.1:$TUNNEL_PORT and runs one `container exec` per connection that pipes
# to the API server inside the control-plane node. container exec uses the host-VM channel, which
# the VPN does not see. The API server certificate already includes 127.0.0.1.
api_tunnel() {
  need socat socat
  local pidf="$RUN_DIR/api-$CLUSTER_NAME.pid" script="$RUN_DIR/api-$CLUSTER_NAME.sh"
  mkdir -p "$RUN_DIR"
  if [ "$(curl -sk --max-time 5 "https://127.0.0.1:$TUNNEL_PORT/readyz" 2>/dev/null || true)" != ok ] \
     && ! { [ -f "$pidf" ] && kill -0 "$(cat "$pidf")" 2>/dev/null; }; then
    cat > "$script" <<SH
#!/bin/bash
exec container exec -i '$CLUSTER_NAME' bash -c 'command -v socat >/dev/null && exec socat - TCP:127.0.0.1:6443; exec 3<>/dev/tcp/127.0.0.1/6443; cat <&3 & cat >&3; kill \$! 2>/dev/null'
SH
    chmod 700 "$script"
    nohup socat "TCP-LISTEN:$TUNNEL_PORT,bind=127.0.0.1,fork,reuseaddr" "EXEC:$script" >"$RUN_DIR/api-$CLUSTER_NAME.log" 2>&1 &
    echo $! > "$pidf"; sleep 1
    kill -0 "$(cat "$pidf")" 2>/dev/null || die "The tunnel did not start; see $RUN_DIR/api-$CLUSTER_NAME.log (port $TUNNEL_PORT in use?)"
  fi
  command kubectl config set-cluster "$(kube_cluster)" --server="https://127.0.0.1:$TUNNEL_PORT" >/dev/null
  log "kubectl reaches $CLUSTER_NAME through container exec on https://127.0.0.1:$TUNNEL_PORT"
}

# Point the context at the node's own address when Apple's localhost forward does not answer.
api_direct() {
  local ip; ip="$(node_ip)"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [ "$(curl -sk --max-time 5 "https://$ip:6443/readyz" 2>/dev/null || true)" = ok ] || return 1
  command kubectl config set-cluster "$(kube_cluster)" --server="https://$ip:6443" >/dev/null
  warn "Using the node address https://$ip:6443 for the API server"
}

wait_api() {
  local i=0 limit="${API_WAIT:-300}"
  if [ "$API_TUNNEL" = always ] || { [ "$API_TUNNEL" = auto ] && vpn_blocks; }; then
    log "The route to $CLUSTER_NAME goes through a VPN (or API_TUNNEL=always); using the container exec tunnel"
    api_tunnel
  fi
  log "Waiting for the API server"
  until k get --raw /readyz --request-timeout=10s >/dev/null 2>&1; do
    i=$((i + 10))
    if [ "$i" -eq 60 ]; then
      api_direct || { [ "$API_TUNNEL" != never ] && api_tunnel; } || true
    fi
    [ "$i" -lt "$limit" ] || die "API server did not answer in ${limit}s. Check: container exec $CLUSTER_NAME curl -sk https://localhost:6443/readyz; then: $0 tunnel"
    sleep 10
  done
  log "API server is ready"
}

# --- create / delete ------------------------------------------------------------
check_kernel() {
  container exec "$CLUSTER_NAME" sh -c 'ip link add poc-vx type vxlan id 42 dstport 4789 && ip link del poc-vx' >/dev/null 2>&1 \
    || die "The node kernel has no VXLAN support, which Calico needs. Run: $0 kernel, then $0 delete and $0 create"
}

use_context() {
  local found
  found="$(command kubectl config get-contexts -o name | grep -x "$CLUSTER_NAME" || command kubectl config get-contexts -o name | grep -F "$CLUSTER_NAME" | head -n1 || true)"
  [ -n "$found" ] || die "No kubectl context for $CLUSTER_NAME after create"
  [ "$found" = "$CLUSTER_NAME" ] || { command kubectl config delete-context "$CLUSTER_NAME" >/dev/null 2>&1 || true; command kubectl config rename-context "$found" "$CLUSTER_NAME" >/dev/null; }
  command kubectl config use-context "$CLUSTER_NAME" >/dev/null
}

# Apple's virtual NIC with TSO/GSO/GRO on can stall VXLAN traffic between nodes; turn them off.
nic_offload_off() {
  local n
  for n in $(k get nodes -o jsonpath='{.items[*].metadata.name}'); do
    container exec "$n" bash -c 'for i in $(ls /sys/class/net); do case $i in lo|cali*|vxlan*|tunl*) ;; *) ethtool -K "$i" tso off gso off gro off 2>/dev/null || true ;; esac; done' \
      </dev/null >/dev/null 2>&1 || warn "Could not turn off NIC offload on node $n"
  done
}

install_calico() {
  local pod_cidr
  pod_cidr="$(k -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | awk '/podSubnet:/ {print $2}')"
  export POD_CIDR="${pod_cidr:-10.244.0.0/16}"
  log "Calico $CALICO_VERSION (VXLAN, BGP off, pod CIDR $POD_CIDR)"
  local values; values="$(mktemp -t calico-values).yaml"
  perl -pe 's/\$\{(\w+)\}/exists $ENV{$1} ? $ENV{$1} : $&/ge' "$HERE/calico-values.yaml" > "$values"
  helm repo add projectcalico "$CALICO_REPO" >/dev/null 2>&1 || true
  helm repo update projectcalico >/dev/null
  log "Loading Calico images into the nodes (pulled on the Mac)"
  preload_images $(calico_images -f "$values")
  helm upgrade --install calico projectcalico/tigera-operator --version "$CALICO_VERSION" \
    -n tigera-operator --create-namespace -f "$values" --wait --timeout 10m
  rm -f "$values"
  log "Waiting for nodes to become Ready"
  k wait --for=condition=Ready nodes --all --timeout=10m
}

# Storage class poc-local, and the Gitea and Keycloak images, so that scripts/12-real-apps.sh needs no
# download later. Everything is pulled on the Mac and imported into the nodes.
install_storage() {
  "$HERE/../../scripts/install-storage.sh"
  if [ "${LOAD_REAL_APPS:-true}" = true ]; then
    log "Loading the Gitea and Keycloak images into the nodes (pulled on the Mac)"
    "$HERE/../../scripts/preload-images.sh" real || warn "Some images were not loaded; scripts/12-real-apps.sh tries again"
  fi
}

# cluster_exists: the cluster command lists it, or its control-plane node container answers.
cluster_exists() {
  cluster_cmd list 2>/dev/null | awk '{print $1}' | grep -qx "$CLUSTER_NAME" && return 0
  container list --all 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CLUSTER_NAME" && return 0
  container exec "$CLUSTER_NAME" true </dev/null >/dev/null 2>&1
}

cmd_create() {
  need jq; need curl; need helm   # helm on the Mac downloads charts; the node has no internet
  [ "$KUBE_ACCESS" = exec ] || need kubectl
  ensure_system
  if cluster_exists; then
    log "Cluster $CLUSTER_NAME already exists: nothing to create ($0 storage adds local storage to it, $0 delete to start over)"; return 0
  fi
  local args=(create --name "$CLUSTER_NAME" --node-image "$NODE_IMAGE" --cni NONE --cpus "$NODE_CPUS" --memory "$CP_MEMORY")
  [ "$WORKERS" -gt 0 ] && args+=(--workers "count=$WORKERS,cpus=$NODE_CPUS,memory=$WORKER_MEMORY")
  [ "$SHARED_IMAGE_STORE" = true ] && args+=(--shared-image-store)
  log "Creating $CLUSTER_NAME ($NODE_IMAGE, $WORKERS worker(s)), CNI none"
  cluster_cmd ${args[@]+"${args[@]}"}
  if [ "$KUBE_ACCESS" = exec ]; then
    log "Waiting for the API server (checked inside the node through container exec)"
    local i=0; until k get --raw /readyz --request-timeout=10s >/dev/null 2>&1; do
      i=$((i + 10)); [ "$i" -lt "${API_WAIT:-300}" ] || die "API server did not answer inside $CLUSTER_NAME in ${API_WAIT:-300}s"; sleep 10; done
  else
    use_context
    wait_api
  fi
  relay_start; trap relay_stop EXIT   # images pods cannot pull are pulled on the Mac and loaded
  check_kernel
  nic_offload_off
  install_calico
  install_storage
  relay_stop; trap - EXIT
  k get nodes -o wide
  if [ "$KUBE_ACCESS" = exec ]; then
    log "Cluster $CLUSTER_NAME is ready. kubectl runs inside the node: container exec $CLUSTER_NAME kubectl ... (or source vault/00-env.sh for the wrapper)"
  else
    log "Cluster $CLUSTER_NAME is ready (context $CLUSTER_NAME). After a sleep or restart, if kubectl hangs: $0 tunnel"
  fi
}

cmd_tunnel() {
  if [ "${1:-}" = --stop ]; then tunnel_stop; log "Stopped the API tunnel"; return; fi
  api_tunnel
  k get --raw /readyz --request-timeout=20s >/dev/null 2>&1 || die "Tunnel is up but the API server does not answer"
}

cmd_delete() {
  tunnel_stop
  cluster_cmd delete --name "$CLUSTER_NAME" >/dev/null 2>&1 || cluster_cmd delete "$CLUSTER_NAME" >/dev/null 2>&1 || true
  command kubectl config delete-context "$CLUSTER_NAME" >/dev/null 2>&1 || true
  command kubectl config delete-cluster "$CLUSTER_NAME" >/dev/null 2>&1 || true
  log "Deleted $CLUSTER_NAME"
}

case "${1:-}" in
  kernel) cmd_kernel ;;
  exists) if cluster_exists; then echo "$CLUSTER_NAME exists"; else echo "$CLUSTER_NAME not found"; exit 1; fi ;;
  create) cmd_create ;;
  tunnel) shift; cmd_tunnel "$@" ;;
  storage) ensure_system; cluster_exists || die "Cluster $CLUSTER_NAME not found: run $0 create"; install_storage ;;
  delete) cmd_delete ;;
  images)
    case "${2:-}" in
      --watch) while :; do image_relay_once; sleep 15; done ;;
      --all)   "$HERE/../../scripts/preload-images.sh" ;;
      *)       image_relay_once ;;
    esac ;;
  load-image) [ -n "${2:-}" ] || die "Usage: $0 load-image IMAGE"; load_image "$2" ;;
  *) awk 'NR>1 && /^#/ {print; next} NR>1 {exit}' "$0"; exit 1 ;;
esac
