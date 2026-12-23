#!/usr/bin/env bash
# Two real open source applications on Option E, next to the sample apps (run after steps 1 and 2):
#   gitea    (appno5)  gitea-web, gitea-db (Postgres), gitea-redis      Git server
#   keycloak (appno6)  keycloak-server, keycloak-db (Postgres)          login server
# Stock images that only read Kubernetes Secrets. Each app is one Vault client, so this adds 2.
#
#   scripts/12-real-apps.sh            vault + deploy + test
#   scripts/12-real-apps.sh images     list the images (scripts/preload-images.sh real loads them)
#   scripts/12-real-apps.sh vault      secrets, policies, entities and roles
#   scripts/12-real-apps.sh deploy     apply the manifests and wait until both apps are ready
#   scripts/12-real-apps.sh test       log in to both apps with the Vault passwords; isolation; client identity
#   scripts/12-real-apps.sh rotate     change the Redis and Keycloak database passwords in Vault, then check
#   scripts/12-real-apps.sh restart    write data, replace every pod, check that the data is still there
#   scripts/12-real-apps.sh clean      remove both apps, their data, secrets, policies and roles
#
# IMAGE_REGISTRY=registry.example.com  pull the images from a mirror that keeps the same paths
#                                      (docker.io/library/redis:7.4 -> registry.example.com/library/redis:7.4)
# STORAGE_CLASS=<class>                storage class for the four volumes (default poc-local, which is
#                                      installed if missing; platform/local-storage)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export POC_APPS_FILE="$ROOT/apps/real/apps.txt"
. "$ROOT/vault/00-env.sh"
APPS="gitea keycloak"
MOUNT=jwt-k8s
STORAGE_CLASS="${STORAGE_CLASS:-poc-local}"
CMD="${1:-all}"

[ "$KV_LEAF" = service ] || { echo "The real apps need KV_LEAF=service: their services hold different keys" >&2; exit 1; }
p_of() { echo "$KV_MOUNT/$(kv_path "$1" "$2")"; }
rnd()  { openssl rand -hex 16; }
fill() { sed "s|image: docker.io/|image: ${IMAGE_REGISTRY:-docker.io}/|; s|\${STORAGE_CLASS}|$STORAGE_CLASS|"; }

do_images() {   # the apps, plus the storage provisioner when it is the POC's own
  local files=("$ROOT"/apps/real/*/0[1-9]-*.yaml)
  [ "$STORAGE_CLASS" = poc-local ] && files+=("$ROOT/platform/local-storage/local-storage.yaml")
  cat "${files[@]}" | fill | _images_in
}

# seed APP SVC key=value...: write a secret only if the path is empty. The databases keep the password
# they were created with, so running this twice must not generate new ones.
seed() {
  local p; p="$(p_of "$1" "$2")"; shift 2
  if vault kv get "$p" >/dev/null 2>&1; then echo "kept    $p"; return 0; fi
  vault kv put "$p" "$@" >/dev/null; echo "written $p"
}

do_vault() {
  require_vault || exit 1
  if [ "${DRY_RUN:-0}" = 1 ]; then
    echo "# Secrets to create (choose the values; equal names within an app hold equal values):"
    echo "#   $(p_of gitea gitea-web): DB_USER DB_PASSWORD REDIS_PASSWORD SECRET_KEY ADMIN_USER ADMIN_PASSWORD"
    echo "#   $(p_of gitea gitea-db): DB_USER DB_PASSWORD"
    echo "#   $(p_of gitea gitea-redis): REDIS_PASSWORD"
    echo "#   $(p_of keycloak keycloak-server): DB_USER DB_PASSWORD ADMIN_USER ADMIN_PASSWORD"
    echo "#   $(p_of keycloak keycloak-db): DB_USER DB_PASSWORD"
  else
    # Each service reads only its own path, so a password two services share is stored in both paths.
    local gdb gredis kdb
    gdb="$(vault kv get -field=DB_PASSWORD "$(p_of gitea gitea-db)" 2>/dev/null || rnd)"
    gredis="$(vault kv get -field=REDIS_PASSWORD "$(p_of gitea gitea-redis)" 2>/dev/null || rnd)"
    kdb="$(vault kv get -field=DB_PASSWORD "$(p_of keycloak keycloak-db)" 2>/dev/null || rnd)"
    seed gitea gitea-db       DB_USER=gitea DB_PASSWORD="$gdb"
    seed gitea gitea-redis    REDIS_PASSWORD="$gredis"
    seed gitea gitea-web      DB_USER=gitea DB_PASSWORD="$gdb" REDIS_PASSWORD="$gredis" \
                              SECRET_KEY="$(rnd)" ADMIN_USER=poc-admin ADMIN_PASSWORD="$(rnd)"
    seed keycloak keycloak-db     DB_USER=keycloak DB_PASSWORD="$kdb"
    seed keycloak keycloak-server DB_USER=keycloak DB_PASSWORD="$kdb" ADMIN_USER=poc-admin ADMIN_PASSWORD="$(rnd)"
  fi
  while read -r app svc; do
    kv_policy "$app" "$svc" | vault policy write "$app-$svc" -
  done < "$APPS_FILE"
  "$ROOT/vault/02-option-e-jwt.sh"      # same entity, alias and role setup as the sample apps
}

with_ns() {
  if [ -n "${VAULT_NAMESPACE:-}" ]; then sed "s|^spec:$|spec:\n  namespace: $VAULT_NAMESPACE|" "$1"; else cat "$1"; fi
}

do_deploy() {
  "$ROOT/scripts/preload-images.sh" real || echo "!! image preload failed; continuing (the image relay loads images pods get stuck on)" >&2
  relay_start; trap relay_stop EXIT
  if ! kubectl get storageclass "$STORAGE_CLASS" >/dev/null 2>&1; then
    [ "$STORAGE_CLASS" = poc-local ] || { echo "Storage class $STORAGE_CLASS does not exist in this cluster" >&2; exit 1; }
    "$ROOT/scripts/install-storage.sh"
  fi
  for app in $APPS; do
    kubectl apply -f "$ROOT/apps/real/$app/00-namespace.yaml"
    with_ns "$ROOT/apps/real/$app/auth-option-e.yaml" | kubectl apply -f -
    for f in "$ROOT"/apps/real/"$app"/0[1-9]-*.yaml; do render_app "$app" "$f" | fill | kubectl apply -f -; done
  done
  echo "Waiting for both applications (Keycloak's first start takes a minute or more)"
  while read -r app svc; do
    kubectl -n "$app" rollout status "deploy/$svc" --timeout=420s || {
      kubectl -n "$app" get vaultstaticsecret,pvc,pods >&2
      kubectl -n "$app" describe vaultstaticsecret "$svc" | tail -8 >&2
      exit 1; }
  done < "$APPS_FILE"
}

pass=0; fail=0
ok()  { echo "PASS  $*"; pass=$((pass+1)); }
bad() { echo "FAIL  $*"; fail=$((fail+1)); }
result() { echo; echo "Result: $pass passed, $fail failed"; [ "$fail" = 0 ]; }
skey() { kubectl -n "$1" get secret "$2-secrets" -o jsonpath="{.data.$3}" | base64 -d; }
web()  { kubectl -n gitea exec deploy/gitea-web -c gitea -- curl -s -m 20 "$@"; }      # curl from inside the cluster
gitea_login() { web -o /dev/null -w '%{http_code}' -u "$(skey gitea gitea-web ADMIN_USER):$1" http://gitea-web:3000/api/v1/user; }
kc_login() {   # prints "token", or Keycloak's error code (invalid_grant for a wrong password)
  web -d grant_type=password -d client_id=admin-cli -d "username=$(skey keycloak keycloak-server ADMIN_USER)" \
    -d "password=$1" http://keycloak-server.keycloak.svc.cluster.local:8080/realms/master/protocol/openid-connect/token \
    | jq -r 'if .access_token then "token" else .error end' 2>/dev/null || true
}
redis_ping() { kubectl -n gitea exec deploy/gitea-redis -- env REDISCLI_AUTH="$1" redis-cli PING 2>&1 || true; }
# Through the Service, so Postgres asks for the password (it trusts connections from inside its own pod).
pg_login() { kubectl -n "$1" exec "deploy/$1-db" -- env PGPASSWORD="$2" psql -h "$1-db" -U "$1" -d "$1" -tAc 'select 1' 2>/dev/null || true; }
token() { kubectl -n "$1" create token "$2" --audience vault --duration 10m; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got: ${3:-nothing})"; fi; }

app_checks() {
  local h; h="$(web http://gitea-web:3000/api/healthz | jq -r '[.checks["database:ping"][0].status, .checks["cache:ping"][0].status] | join(" ")' 2>/dev/null || true)"
  expect "Gitea reports its database and Redis cache healthy" "pass pass" "$h"
  expect "Gitea admin signs in with the password from Vault" 200 "$(gitea_login "$(skey gitea gitea-web ADMIN_PASSWORD)")"
  expect "Keycloak admin gets a token with the password from Vault" token "$(kc_login "$(skey keycloak keycloak-server ADMIN_PASSWORD)")"
}

do_test() {
  require_vault || exit 1
  local app svc t e own vt other
  echo "== Each service has its own Secret, equal to its Vault path"
  while read -r app svc; do
    if [ "$(kubectl -n "$app" get secret "$svc-secrets" -o json | jq -cS '.data | del(._raw) | map_values(@base64d)')" = \
         "$(vault kv get -format=json "$(p_of "$app" "$svc")" | jq -cS .data.data)" ]; then ok "$app/$svc-secrets"; else bad "$app/$svc-secrets"; fi
  done < "$APPS_FILE"

  echo "== The applications really use the secrets"
  app_checks
  expect "Gitea refuses a wrong admin password" 401 "$(gitea_login wrong)"
  expect "Keycloak refuses a wrong admin password" invalid_grant "$(kc_login wrong)"
  for app in $APPS; do
    expect "$app-db accepts the password from Vault" 1 "$(pg_login "$app" "$(skey "$app" "$app-db" DB_PASSWORD)")"
    expect "$app-db refuses a wrong password" "" "$(pg_login "$app" wrong)"
  done
  expect "gitea-redis accepts the password from Vault" PONG "$(redis_ping "$(skey gitea gitea-redis REDIS_PASSWORD)")"
  case "$(redis_ping wrong)" in *PONG*) bad "gitea-redis accepted a wrong password" ;; *) ok "gitea-redis refuses a wrong password" ;; esac

  echo "== One Vault identity per application, one role and policy per service"
  while read -r app svc; do
    t="$(token "$app" "$svc")"
    e="$(vault write -format=json "auth/$MOUNT/login" role="$svc" jwt="$t" | jq -r .auth.entity_id)"
    own="$(vault read -format=json "identity/entity/name/app-$app" | jq -r .data.id)"
    expect "$svc logs in as app-$app" "$own" "$e"
  done < "$APPS_FILE"
  t="$(token gitea gitea-web)"
  for other in gitea-db keycloak-server; do
    if vault write "auth/$MOUNT/login" role="$other" jwt="$t" >/dev/null 2>&1; then bad "gitea-web used the role $other"; else ok "gitea-web cannot use the role $other"; fi
  done
  vt="$(vault write -field=token "auth/$MOUNT/login" role=gitea-web jwt="$t")"
  if VAULT_TOKEN="$vt" vault kv get "$(p_of gitea gitea-web)" >/dev/null 2>&1; then ok "gitea-web reads its own path"; else bad "gitea-web cannot read its own path"; fi
  for other in "gitea gitea-db" "keycloak keycloak-server"; do
    # shellcheck disable=SC2086
    if VAULT_TOKEN="$vt" vault kv get "$(p_of $other)" >/dev/null 2>&1; then bad "gitea-web read $(p_of $other)"; else ok "gitea-web cannot read $(p_of $other)"; fi
  done
  echo "Vault's client count this month, all applications: $(vault read -format=json sys/internal/counters/activity/monthly 2>/dev/null | jq -r '.data.clients // "not available"' || true)"
  result
}

# restarted NS DEPLOY GENERATION: wait until VSO has restarted the Deployment and the new pod is ready.
gen() { kubectl -n "$1" get deploy "$2" -o jsonpath='{.metadata.generation}'; }
restarted() {
  local i
  for i in $(seq 1 24); do
    if [ "$(gen "$1" "$2")" -gt "$3" ]; then kubectl -n "$1" rollout status "deploy/$2" --timeout=300s; return; fi
    sleep 5
  done
  echo "VSO did not restart $1/$2 within 2 minutes" >&2; return 1
}

do_rotate() {
  require_vault || exit 1
  local old new g1 g2
  echo "== Redis password: change it in Vault only; VSO updates both Secrets and restarts both services"
  old="$(skey gitea gitea-redis REDIS_PASSWORD)"; new="$(rnd)"
  g1="$(gen gitea gitea-redis)"; g2="$(gen gitea gitea-web)"
  vault kv patch "$(p_of gitea gitea-redis)" REDIS_PASSWORD="$new" >/dev/null
  vault kv patch "$(p_of gitea gitea-web)" REDIS_PASSWORD="$new" >/dev/null
  if restarted gitea gitea-redis "$g1" && restarted gitea gitea-web "$g2"; then ok "gitea-redis and gitea-web restarted by VSO"; else bad "gitea did not restart"; fi
  expect "Redis accepts the new password" PONG "$(redis_ping "$new")"
  case "$(redis_ping "$old")" in *PONG*) bad "Redis still accepts the old password" ;; *) ok "Redis refuses the old password" ;; esac

  echo "== Keycloak database password: change it in Postgres (ALTER ROLE), then in Vault; VSO restarts Keycloak"
  old="$(skey keycloak keycloak-db DB_PASSWORD)"; new="$(rnd)"; g1="$(gen keycloak keycloak-server)"
  kubectl -n keycloak exec deploy/keycloak-db -- psql -U keycloak -d keycloak -qc "ALTER ROLE keycloak PASSWORD '$new'"
  vault kv patch "$(p_of keycloak keycloak-db)" DB_PASSWORD="$new" >/dev/null
  vault kv patch "$(p_of keycloak keycloak-server)" DB_PASSWORD="$new" >/dev/null
  if restarted keycloak keycloak-server "$g1"; then ok "keycloak-server restarted by VSO"; else bad "keycloak-server did not restart"; fi
  expect "Postgres accepts the new password" 1 "$(pg_login keycloak "$new")"
  expect "Postgres refuses the old password" "" "$(pg_login keycloak "$old")"

  echo "== Both applications still work"
  app_checks
  result
}

gitea_api() { web -u "$(skey gitea gitea-web ADMIN_USER):$(skey gitea gitea-web ADMIN_PASSWORD)" "$@"; }
gitea_file() { gitea_api "http://gitea-web:3000/api/v1/repos/$(skey gitea gitea-web ADMIN_USER)/storage-check/raw/proof.txt"; }
kc_realm() {   # prints the internal ID of the realm storage-check
  local kc=http://keycloak-server.keycloak.svc.cluster.local:8080 t
  t="$(web -d grant_type=password -d client_id=admin-cli -d "username=$(skey keycloak keycloak-server ADMIN_USER)" \
    -d "password=$(skey keycloak keycloak-server ADMIN_PASSWORD)" "$kc/realms/master/protocol/openid-connect/token" | jq -r .access_token)"
  if [ "${1:-}" = create ]; then
    web -o /dev/null -H "Authorization: Bearer $t" -H 'Content-Type: application/json' -d '{"realm":"storage-check","enabled":true}' "$kc/admin/realms"
  fi
  web -H "Authorization: Bearer $t" "$kc/admin/realms/storage-check" | jq -r '.id // empty'
}

do_restart() {
  local proof realm app svc
  echo "== Volumes"
  kubectl get pvc -n gitea; kubectl get pvc -n keycloak
  echo "== Write data: a Git repository with a file, a Keycloak realm, a Redis key"
  proof="$(rnd)"
  gitea_api -o /dev/null -X DELETE "http://gitea-web:3000/api/v1/repos/$(skey gitea gitea-web ADMIN_USER)/storage-check"
  gitea_api -o /dev/null -H 'Content-Type: application/json' -d '{"name":"storage-check","auto_init":true}' http://gitea-web:3000/api/v1/user/repos
  gitea_api -o /dev/null -H 'Content-Type: application/json' -d "{\"message\":\"proof\",\"content\":\"$(printf %s "$proof" | base64)\"}" \
    "http://gitea-web:3000/api/v1/repos/$(skey gitea gitea-web ADMIN_USER)/storage-check/contents/proof.txt"
  expect "the file is in Gitea" "$proof" "$(gitea_file)"
  realm="$(kc_realm create)"; [ -n "$realm" ] && ok "the realm is in Keycloak" || bad "the realm was not created"
  kubectl -n gitea exec deploy/gitea-redis -- env REDISCLI_AUTH="$(skey gitea gitea-redis REDIS_PASSWORD)" redis-cli SET storage-check "$proof" >/dev/null
  sleep 2   # Redis writes its log to disk every second
  echo "== Replace every pod"
  for app in $APPS; do kubectl -n "$app" delete pod --all --wait=true >/dev/null; done
  while read -r app svc; do kubectl -n "$app" rollout status "deploy/$svc" --timeout=420s; done < "$APPS_FILE"
  echo "== The data is still there"
  expect "the file is still in Gitea" "$proof" "$(gitea_file)"
  expect "the realm is still in Keycloak" "$realm" "$(kc_realm)"
  expect "the key is still in Redis" "$proof" "$(kubectl -n gitea exec deploy/gitea-redis -- env REDISCLI_AUTH="$(skey gitea gitea-redis REDIS_PASSWORD)" redis-cli GET storage-check)"
  app_checks
  result
}

do_clean() {
  local app svc
  for app in $APPS; do kubectl delete namespace "$app" --ignore-not-found --wait=true; done
  while read -r app svc; do
    vault delete "auth/$MOUNT/role/$svc" >/dev/null 2>&1 || true
    vault policy delete "$app-$svc" >/dev/null 2>&1 || true
    vault kv metadata delete "$(p_of "$app" "$svc")" >/dev/null 2>&1 || true
  done < "$APPS_FILE"
  # The entities stay: new ones after a re-run would count as 2 more clients this month.
  echo "Real apps removed. Vault keeps app-gitea and app-keycloak, and still counts them this month (scripts/reset-vault.sh starts from zero)."
}

case "$CMD" in
  images) do_images ;;
  vault)  do_vault ;;
  deploy) do_deploy ;;
  test)   do_test ;;
  rotate) do_rotate ;;
  restart) do_restart ;;
  clean)  do_clean ;;
  all)    do_vault; do_deploy; do_test ;;
  *) echo "Usage: $0 [images|vault|deploy|test|rotate|restart|clean]" >&2; exit 1 ;;
esac
