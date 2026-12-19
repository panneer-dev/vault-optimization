# Option E POC: VSO + JWT auth, one Vault client per application

Proves that Vault Secrets Operator (VSO) with a shared JWT auth mount gives every microservice
its own Vault role and policy, while Vault counts **one client per application** (Option E).
The same two sample apps are then switched to Kubernetes auth (Option D, one identity per
microservice) so both licence models can be compared on one Vault.

| App      | Namespace | Microservices                                                        |
|----------|-----------|----------------------------------------------------------------------|
| payments | payments  | payments-api, payments-ledger, payments-fraud, payments-notifier     |
| orders   | orders    | orders-api, orders-inventory, orders-redis (vendor product: Redis)   |

Expected licence result: Option E = 2 clients, Option D = 7 clients.

## Layout

```
platform/apple-container/  laptop cluster on Apple container + Calico, container exec API tunnel
platform/kind/             alternative kind cluster
platform/                  OIDC discovery RBAC, Vault (Community default, Enterprise optional) and VSO helm values
vault/                     Vault setup: base (audit, counters, KV, policies), Option E (JWT), Option D (Kubernetes auth)
apps/                      per-app manifests: ServiceAccount + VaultStaticSecret + Deployment per microservice,
                           plus auth-option-e.yaml / auth-option-d.yaml (one VaultAuth per microservice)
scripts/                   create lab, deploy apps, automated tests, scale test, licence report, cleanup
```

## Laptop cluster: Apple container + Calico

`platform/apple-container/install-cluster.sh` follows the local dev project (vks-mac-localdev,
`vksctl localcluster`): Apple container's own cluster command (kubeadm on `kindest/node`, one VM
per node) created with `--cni NONE`, then Calico from the tigera-operator chart with VXLAN and BGP
off. When a VPN owns the route to the node VMs, kubectl goes through a socat listener on
`127.0.0.1:7499` that runs `container exec` into the control-plane node and pipes to the API
server on 6443.

```bash
brew install socat helm kubectl jq vault          # plus Apple container >= 1.7.1 (macOS 26 for workers)
platform/apple-container/install-cluster.sh kernel   # once per Mac: node kernel with VXLAN for Calico
platform/apple-container/install-cluster.sh create   # cluster vso-poc + Calico
platform/apple-container/install-cluster.sh tunnel   # after sleep/restart if kubectl hangs
API_TUNNEL=always platform/apple-container/install-cluster.sh create   # force the tunnel from the start
```

## Run it

Vault Community (OSS) in dev mode is the default; no licence is needed. Do not run against a
production Vault: POC clients count toward that Vault's licence.

```bash
scripts/01-create-lab.sh                       # Apple container cluster + Vault CE (dev) + VSO
#   RUNTIME=kind scripts/01-create-lab.sh       # kind instead of Apple container
#   VAULT_EDITION=ent VAULT_LICENSE=... scripts/01-create-lab.sh   # Vault Enterprise instead of CE
kubectl -n vault port-forward svc/vault 8200:8200 &   # keep running
vault/01-base.sh                               # audit log, client counting (enabled explicitly), KV, policies
vault/02-option-e-jwt.sh                       # JWT mount, 1 entity per app, 1 role per microservice
vault/03-option-d-kubernetes.sh                # Kubernetes auth mount for the comparison

scripts/02-deploy-apps.sh option-e             # deploy both apps on Option E
scripts/03-run-tests.sh                        # TC-02..TC-06
scripts/05-scale-test.sh                       # TC-07: replicas + new microservice add no client
scripts/04-license-report.sh                   # TC-08 + TC-10 (per app, per microservice usage)

scripts/02-deploy-apps.sh option-d             # switch the same apps to Option D
MOUNT=kubernetes scripts/03-run-tests.sh       # same isolation checks on Option D
scripts/04-license-report.sh                   # TC-09: per-microservice clients

scripts/99-cleanup.sh
```

Reports land in `./report/` (`clients.tsv`, `clients-per-app.tsv`, `usage-per-microservice.tsv`,
raw `monthly.json`, `export.jsonl`, `audit.log`).

### Vault Community differences

* Client counting is off by default on Community; `vault/01-base.sh` turns it on.
* Community counts clients with the same entity rules as Enterprise, but has no licence or
  billing period, so the numbers show how Enterprise would count, not a bill.
* `activity/monthly` gives the current month. The historical `activity` endpoint excludes the
  current month on Community, so the report does not use it.
* If `activity/export` returns nothing for the current month, the report builds the per-client
  records from the identity store (entities with an alias on `jwt-k8s` or `kubernetes`).
* TC-13 (replicated pair) needs Enterprise performance replication; it cannot run on Community.

## How the identity model works

* One JWT mount (`jwt-k8s`) trusts the cluster's service-account issuer.
* Every role sets `user_claim=/kubernetes.io/namespace` (JSON pointer), so the Vault entity alias is
  the **namespace = application**. A pre-created entity `app-<app>` holds that alias, so all
  microservices of an app share one entity = **one billable client**.
* Each role pins `bound_claims` to its namespace **and** service account, and attaches only that
  microservice's policy (`<app>-<service>` reading `kv/data/poc/<app>/<service>`).
* `claim_mappings` copies the service account name into token metadata, so the audit log still
  shows logins and reads **per microservice** for visibility and chargeback.

Option D uses Kubernetes auth with `alias_name_source=serviceaccount_uid`, so every service
account becomes its own entity: one client per microservice.

The step-by-step guide with test cases and expected results is the "Option E POC guide" doc.
