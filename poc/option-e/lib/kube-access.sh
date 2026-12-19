# How the scripts reach the cluster. Sourced by vault/00-env.sh and the Apple container installer.
#
#   KUBE_ACCESS=exec (default)  kubectl and helm run INSIDE the control-plane node through
#                               `container exec`, using the node's admin kubeconfig. Nothing on the
#                               Mac talks to the API server, so this works when every network path
#                               to it is blocked (VPN, security agent). For the local Vault, the
#                               vault CLI also runs inside the vault-0 pod (no port-forward needed).
#   KUBE_ACCESS=tunnel          kubectl on the Mac through a socat listener on 127.0.0.1 that runs
#                               `container exec` per connection (install-cluster.sh tunnel).
#   KUBE_ACCESS=direct          kubectl on the Mac straight to the API server (kind, or no VPN).
#
# Only Apple container clusters support exec and tunnel; RUNTIME=kind forces direct.

KUBE_ACCESS="${KUBE_ACCESS:-exec}"
[ "${RUNTIME:-apple}" = kind ] && KUBE_ACCESS=direct
CLUSTER_NAME="${CLUSTER_NAME:-vso-poc}"
KUBE_NODE="${KUBE_NODE:-$CLUSTER_NAME}"          # control-plane node = Apple container named after the cluster
NODE_KUBECONFIG=/etc/kubernetes/admin.conf
HELM_VERSION="${HELM_VERSION:-v3.17.3}"
export KUBE_ACCESS CLUSTER_NAME KUBE_NODE

if [ "$KUBE_ACCESS" = exec ]; then
  # _node_run <stdin-mode> cmd...: run in the node. stdin is passed only when a "-" argument asks
  # for it, so loops that read from a file (while read ...; done < file) keep their input.
  _node_run() {
    local want_in="$1"; shift
    if [ "$want_in" = 1 ]; then container exec -i "$KUBE_NODE" "$@"
    else container exec "$KUBE_NODE" "$@" </dev/null; fi
  }
  # _node_args: copy local files named by -f/--values/--from-file into the node (/tmp/poc-files),
  # drop --context/--kube-context (the node has one admin context), and print the new arg list
  # NUL-separated. Sets _NEED_STDIN=1 when an argument is "-".
  _node_args() {
    local a prev="" n=0 dest out=()
    _NEED_STDIN=0
    while [ $# -gt 0 ]; do
      a="$1"; shift
      case "$a" in
        --context|--kube-context) shift; continue ;;
        --context=*|--kube-context=*) continue ;;
        -) _NEED_STDIN=1 ;;
        --from-file=*)
          local spec="${a#--from-file=}" key="" src
          if [[ "$spec" == *=* ]]; then key="${spec%%=*}="; src="${spec#*=}"; else src="$spec"; fi
          if [ -f "$src" ]; then
            n=$((n+1)); dest="/tmp/poc-files/$n-$(basename "$src")"
            container exec -i "$KUBE_NODE" sh -c "mkdir -p /tmp/poc-files && cat > '$dest'" < "$src"
            a="--from-file=$key$dest"
          fi ;;
        *)
          if { [ "$prev" = -f ] || [ "$prev" = --values ] || [ "$prev" = --filename ]; } && [ -f "$a" ]; then
            n=$((n+1)); dest="/tmp/poc-files/$n-$(basename "$a")"
            container exec -i "$KUBE_NODE" sh -c "mkdir -p /tmp/poc-files && cat > '$dest'" < "$a"
            a="$dest"
          fi ;;
      esac
      out+=("$a"); prev="$a"
    done
    printf '%s\0' "${out[@]}"
  }
  kubectl() {
    local args=(); _NEED_STDIN=0
    while IFS= read -r -d '' x; do args+=("$x"); done < <(_node_args "$@")
    case " $* " in *" - "*|*" -f - "*|*" -i "*) _NEED_STDIN=1 ;; esac
    _node_run "$_NEED_STDIN" env KUBECONFIG="$NODE_KUBECONFIG" kubectl "${args[@]}"
  }
  _ensure_node_helm() {
    container exec "$KUBE_NODE" sh -c 'command -v helm >/dev/null' </dev/null 2>&1 && return 0
    echo "==> Installing helm $HELM_VERSION in node $KUBE_NODE" >&2
    container exec "$KUBE_NODE" sh -c "set -e; a=\$(uname -m); case \$a in aarch64|arm64) a=arm64;; x86_64) a=amd64;; esac;
      curl -fsSL https://get.helm.sh/helm-$HELM_VERSION-linux-\$a.tar.gz | tar -xz -C /tmp && mv /tmp/linux-\$a/helm /usr/local/bin/helm" </dev/null
  }
  helm() {
    _ensure_node_helm
    local args=(); _NEED_STDIN=0
    while IFS= read -r -d '' x; do args+=("$x"); done < <(_node_args "$@")
    _node_run "$_NEED_STDIN" env KUBECONFIG="$NODE_KUBECONFIG" HOME=/root helm "${args[@]}"
  }
fi
