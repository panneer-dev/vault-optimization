# Shared helper: enable and configure a JWT auth mount that trusts the POC cluster's
# service-account tokens.  Usage: configure_jwt_mount <mount-path>
#   JWT_KEYS=discovery  Vault runs in the cluster and fetches the JWKS via OIDC discovery
#   JWT_KEYS=pubkeys    Vault runs outside (test or external Enterprise): upload the JWKS as PEM.
#                       Re-run after the cluster is recreated, since its signing key changes.
configure_jwt_mount() {
  local mount="$1" issuer
  vault auth enable -path="$mount" jwt || true
  issuer="$(kubectl get --raw /.well-known/openid-configuration | jq -r .issuer)"
  if [ "$JWT_KEYS" = discovery ]; then
    # kubeadm-based clusters (kind, Apple container) issue https://kubernetes.default.svc.cluster.local,
    # which Vault resolves from its own pod.
    local ca; ca="$(kubectl -n vault exec vault-0 -- cat /var/run/secrets/kubernetes.io/serviceaccount/ca.crt)"
    vault write "auth/$mount/config" oidc_discovery_url="$issuer" oidc_discovery_ca_pem="$ca" bound_issuer="$issuer"
  else
    local keys=() pem
    while IFS= read -r -d '' pem; do keys+=("jwt_validation_pubkeys=$pem"); done < <(
      kubectl get --raw /openid/v1/jwks | python3 -I "$POC_ROOT/vault/jwks-to-pem.py" \
        | awk '/BEGIN/{k=""} {k=k $0 "\n"} /END/{printf "%s%c", k, 0}')
    [ "${#keys[@]}" -gt 0 ] || { echo "no signing keys found in the cluster JWKS" >&2; return 1; }
    vault write "auth/$mount/config" ${keys[@]+"${keys[@]}"} bound_issuer="$issuer"
  fi
}

# mount_accessor <mount-path>: the accessor, or a placeholder in DRY_RUN when the mount does not exist yet.
mount_accessor() {
  local a; a="$(vault auth list -format=json 2>/dev/null | jq -r ".\"$1/\".accessor // empty")"
  echo "${a:-<accessor-of-$1>}"
}
