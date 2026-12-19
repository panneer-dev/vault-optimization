# Source this file:  . vault/00-env.sh
# Requires: kubectl -n vault port-forward svc/vault 8200:8200  (in another terminal)
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN=root                 # dev-mode root token, POC only
export POC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
export APPS_FILE="$POC_ROOT/apps/apps.txt"   # lines of "<app> <microservice>"
