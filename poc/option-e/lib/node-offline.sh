# Everything a node needs from the internet is fetched on the Mac and copied in, because the
# node VMs have no egress on corporate laptops (VPN and proxy rules apply to the Mac only).
# Same approach as vks-mac-localdev (image relay, load-image). Sourced by lib/kube-access.sh.
#
#   helm binary   downloaded on the Mac for the node's architecture, copied to /usr/local/bin/helm
#   helm charts   `helm repo add/update` and `helm pull` run on the Mac; the node installs from
#                 the copied .tgz
#   images        every image (Calico, Vault, VSO, sample apps, Redis) is pulled on the Mac,
#                 saved and imported into each node with ctr before it is used; pull policies
#                 are IfNotPresent. The image relay catches anything missed (ErrImagePull)
CACHE_DIR="${CACHE_DIR:-$HOME/.vso-poc/cache}"
IMAGE_RELAY="${IMAGE_RELAY:-auto}"          # auto | never

_olog() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }

# node_arch -> arm64 | amd64
node_arch() {
  local a; a="$(container exec "$KUBE_NODE" uname -m </dev/null 2>/dev/null || echo aarch64)"
  case "$a" in aarch64|arm64) echo arm64 ;; x86_64|amd64) echo amd64 ;; *) echo "$a" ;; esac
}

# ensure_node_helm: helm in the node, from a download made on the Mac.
_ensure_node_helm() {
  container exec "$KUBE_NODE" sh -c 'command -v helm >/dev/null' </dev/null >/dev/null 2>&1 && return 0
  local arch tgz dir
  arch="$(node_arch)"; mkdir -p "$CACHE_DIR"
  tgz="$CACHE_DIR/helm-$HELM_VERSION-linux-$arch.tar.gz"; dir="$CACHE_DIR/helm-$HELM_VERSION-linux-$arch"
  if [ ! -s "$tgz" ]; then
    _olog "Downloading helm $HELM_VERSION (linux/$arch) on the Mac"
    curl -fSL --retry 3 -o "$tgz.part" "https://get.helm.sh/helm-$HELM_VERSION-linux-$arch.tar.gz" && mv "$tgz.part" "$tgz"
  fi
  mkdir -p "$dir" && tar -xzf "$tgz" -C "$dir"
  for n in $(_all_nodes); do
    _olog "Copying helm into node $n"
    container exec -i "$n" sh -c 'cat > /usr/local/bin/helm && chmod 755 /usr/local/bin/helm' < "$dir/linux-$arch/helm"
  done
}

# _all_nodes: node names = Apple container names (kubectl runs in the control-plane node).
_all_nodes() {
  container exec "$KUBE_NODE" env KUBECONFIG="$NODE_KUBECONFIG" kubectl get nodes \
    -o jsonpath='{.items[*].metadata.name}' </dev/null 2>/dev/null || echo "$KUBE_NODE"
}

# chart_to_node REF VERSION -> path of the chart .tgz inside the node. REF is repo/chart (repo
# added on the Mac with helm repo add) or oci://... ; the download happens on the Mac.
chart_to_node() {
  local ref="$1" ver="$2" dir tgz dest
  command -v helm >/dev/null || { echo "helm is needed on the Mac to download charts (brew install helm)" >&2; return 1; }
  dir="$CACHE_DIR/charts/$(echo "$ref" | tr '/:' '__')${ver:+-$ver}"; mkdir -p "$dir"
  tgz="$(ls "$dir"/*.tgz 2>/dev/null | head -n1 || true)"
  if [ -z "$tgz" ]; then
    _olog "Downloading chart $ref ${ver:+$ver }on the Mac"
    command helm pull "$ref" ${ver:+--version "$ver"} -d "$dir" >&2
    tgz="$(ls "$dir"/*.tgz | head -n1)"
  fi
  dest="/tmp/poc-charts/$(basename "$tgz")"
  container exec -i "$KUBE_NODE" sh -c "mkdir -p /tmp/poc-charts && cat > '$dest'" < "$tgz"
  echo "$dest"
}

# --- images ---------------------------------------------------------------------------------
# Every image the POC needs is pulled on the Mac and imported into each node's containerd
# before the chart or manifest that uses it is applied (preload_images). Pull policies are
# IfNotPresent, so kubelet uses the imported copy. The relay below is only a safety net for
# an image the lists missed.
PRELOAD_IMAGES="${PRELOAD_IMAGES:-true}"     # true | false

# norm_image IMG -> the name containerd stores (busybox:1.36 -> docker.io/library/busybox:1.36)
norm_image() {
  local i="$1" first="${1%%/*}"
  case "$i" in
    */*) case "$first" in *.*|*:*|localhost) echo "$i" ;; *) echo "docker.io/$i" ;; esac ;;
    *) echo "docker.io/library/$i" ;;
  esac
}
_node_has_image() {
  container exec "$1" ctr --namespace k8s.io images ls -q </dev/null 2>/dev/null | grep -Fxq "$(norm_image "$2")"
}

# load_image IMG: pull on the Mac (if needed) and import into every node that lacks it.
load_image() {
  local img="$1" tmp="" n arch; arch="$(node_arch)"
  for n in $(_all_nodes); do
    _node_has_image "$n" "$img" && continue
    if [ -z "$tmp" ]; then
      tmp="$(mktemp -d)"
      container image inspect "$img" >/dev/null 2>&1 || {
        _olog "Pulling $img on the Mac"
        container image pull --platform "linux/$arch" "$img" >/dev/null || { rm -rf "$tmp"; return 1; }; }
      container image save --platform "linux/$arch" --output "$tmp/image.tar" "$img" 2>/dev/null \
        || container image save --output "$tmp/image.tar" "$img" || { rm -rf "$tmp"; return 1; }
    fi
    _olog "Loading $img into $n"
    container exec -i "$n" ctr --namespace k8s.io images import --platform "linux/$arch" - < "$tmp/image.tar" >/dev/null \
      || _olog "Could not import $img into $n"
  done
  [ -z "$tmp" ] || rm -rf "$tmp"
}

# preload_images IMG...: load each image (duplicates and blanks ignored).
preload_images() {
  [ "$PRELOAD_IMAGES" = true ] || return 0
  [ "${RUNTIME:-apple}" = kind ] && return 0   # kind nodes pull through the host's network
  command -v container >/dev/null || return 0
  local img
  for img in $(printf '%s\n' "$@" | awk 'NF' | sort -u); do load_image "$img" || _olog "Could not preload $img (the relay will retry)"; done
}

# _images_in: image references in rendered YAML on stdin.
_images_in() { tr -d "\"'" | sed -nE 's/^[[:space:]-]*image:[[:space:]]*([^[:space:]]+).*/\1/p' | sort -u; }

# chart_images REF VERSION [helm template args...]: images a chart renders with these values
# (rendered on the Mac).
chart_images() {
  local ref="$1" ver="$2"; shift 2
  # --kube-version: some charts (VSO) require a newer Kubernetes than helm's offline default.
  local out
  if ! out="$(command helm template poc "$ref" ${ver:+--version "$ver"} --kube-version "${KUBE_VERSION:-1.34.0}" "$@" 2>&1)"; then
    _olog "Could not list the images of $ref (helm template failed); the image relay will load them instead: $(echo "$out" | tail -n1)"
    return 0
  fi
  echo "$out" | _images_in
}

# manifest_images FILE...: images in plain manifests.
manifest_images() { cat "$@" | _images_in || true; }

# calico_images: the operator image plus the Calico images the operator deploys. The list
# comes from the operator itself (--print-images=list), else the standard component set.
CALICO_COMPONENTS="${CALICO_COMPONENTS:-node cni kube-controllers typha pod2daemon-flexvol csi node-driver-registrar}"
calico_images() {
  local op list c re
  op="$(chart_images projectcalico/tigera-operator "$CALICO_VERSION" "$@" | grep -m1 'tigera/operator' || true)"
  [ -n "$op" ] && echo "$op"
  re="/calico/($(echo "$CALICO_COMPONENTS" | tr ' ' '|')):"
  list=""
  if [ -n "$op" ]; then
    container image inspect "$op" >/dev/null 2>&1 || container image pull --platform "linux/$(node_arch)" "$op" >/dev/null 2>&1 || true
    list="$(container run --rm "$op" --print-images=list 2>/dev/null | grep -E "$re" | grep -v windows || true)"
  fi
  if [ -n "$list" ]; then echo "$list"
  else for c in $CALICO_COMPONENTS; do echo "${CALICO_IMAGE_REGISTRY:-docker.io}/calico/$c:$CALICO_VERSION"; done; fi
}

# image_relay_once: pods stuck pulling -> pull on the Mac, import into nodes, delete the pods.
image_relay_once() {
  local lines ns pod img
  lines="$(container exec "$KUBE_NODE" env KUBECONFIG="$NODE_KUBECONFIG" kubectl get pods -A -o json </dev/null 2>/dev/null | jq -r '
    .items[] | . as $p
    | ([$p.status.containerStatuses[]?, $p.status.initContainerStatuses[]?]
       | .[] | select((.state.waiting.reason // "") | test("ErrImagePull|ImagePullBackOff")) | .name) as $n
    | ($p.spec.containers + ($p.spec.initContainers // []))[] | select(.name == $n)
    | "\($p.metadata.namespace)\t\($p.metadata.name)\t\(.image)"' 2>/dev/null || true)"
  [ -n "$lines" ] || return 0
  while IFS=$'\t' read -r ns pod img; do
    [ -n "$img" ] || continue
    _olog "Image relay: $ns/$pod waits for $img"
    load_image "$img" && container exec "$KUBE_NODE" env KUBECONFIG="$NODE_KUBECONFIG" \
      kubectl -n "$ns" delete pod "$pod" --wait=false </dev/null >/dev/null 2>&1 || true
  done <<< "$lines"
}
relay_start() {
  [ "$IMAGE_RELAY" = never ] && return 0
  [ "${RUNTIME:-apple}" = kind ] && return 0   # kind nodes use the host's network
  command -v jq >/dev/null || return 0
  mkdir -p "$HOME/.vso-poc/run"
  ( while :; do image_relay_once; sleep 15; done ) >>"$HOME/.vso-poc/run/relay.log" 2>&1 &
  RELAY_PID=$!; disown "$RELAY_PID" 2>/dev/null || true
}
relay_stop() {
  [ -n "${RELAY_PID:-}" ] || return 0
  pkill -P "$RELAY_PID" >/dev/null 2>&1 || true; kill "$RELAY_PID" >/dev/null 2>&1 || true; RELAY_PID=""
}
