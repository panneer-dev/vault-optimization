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
platform/   kind cluster, OIDC discovery RBAC, Vault and VSO helm values
vault/      Vault setup: base (audit, counters, KV, policies), Option E (JWT), Option D (Kubernetes auth)
apps/       per-app manifests: ServiceAccount + VaultStaticSecret + Deployment per microservice,
            plus auth-option-e.yaml / auth-option-d.yaml (one VaultAuth per microservice)
scripts/    create lab, deploy apps, automated tests, scale test, licence report, cleanup
```

## Run it

Prerequisites: docker, kind, kubectl, helm, jq, vault CLI, openssl, and a Vault Enterprise
trial or non-production licence in `VAULT_LICENSE`. Do not run against a production Vault:
POC clients count toward that Vault's licence.

```bash
export VAULT_LICENSE=...                       # Enterprise trial / non-prod licence
scripts/01-create-lab.sh                       # kind + Vault Enterprise (dev mode) + VSO
kubectl -n vault port-forward svc/vault 8200:8200 &   # keep running
vault/01-base.sh                               # audit log, client counting, KV, seed secrets, policies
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
