# Option E POC runbook: from an installed cluster to the licence report

Run every command from `poc/option-e`. Each step ends with checks, followed by what to do if a
check fails. This assumes the cluster already exists (`platform/apple-container/install-cluster.sh create`),
Vault Community in the cluster (`VAULT_TARGET=local-oss`, the default) and `KUBE_ACCESS=exec`.

Mac prerequisites: Apple container, `brew install jq helm socat`. The vault CLI is optional for
the local Vault (`brew tap hashicorp/tap && brew install hashicorp/tap/vault`); without it the
scripts run the CLI inside the `vault-0` pod.

## Start over

Two levels. The light reset keeps the cluster and is what you normally want.

```bash
# Light reset (keeps the cluster, Calico, Vault and VSO installs): ~1 minute
scripts/02-deploy-apps.sh clean    # deletes the payments and orders namespaces
scripts/reset-vault.sh             # restarts the dev-mode Vault: empty, client counts back to zero
# then continue at step 2

# Full reset (deletes the cluster): then start at install-cluster.sh create and step 1
scripts/99-cleanup.sh
```

## 0. Shell helpers and cluster health

```bash
alias k='container exec vso-poc kubectl --kubeconfig /etc/kubernetes/admin.conf'
alias v='k -n vault exec vault-0 -- env VAULT_TOKEN=root vault'

k get nodes        # all Ready
k get pods -A      # calico-system and kube-system pods Running
```

If it fails:
* A pod shows `ImagePullBackOff`: `platform/apple-container/install-cluster.sh images`, then check again.
* A node is `NotReady`: `k -n calico-system get pods` and `k describe node <name>`.

## 1. Vault and the Vault Secrets Operator

```bash
scripts/01-create-lab.sh
k -n vault get pod vault-0                        # 1/1 Running
k -n vault-secrets-operator-system get pods       # Running
curl -s http://127.0.0.1:8200/v1/sys/health       # "initialized":true,"sealed":false
```

If it fails:
* Image pull error: `scripts/preload-images.sh vault vso`, then `k -n vault delete pod vault-0`.
* curl gets no answer: `scripts/forward.sh vault vault 8200` (also after the Mac sleeps).

## 2. Vault configuration

```bash
vault/01-base.sh          # ends with the policy list: 7 policies like payments-payments-api
vault/02-option-e-jwt.sh  # ends with 7 roles on jwt-k8s (one per microservice)
v auth list               # shows jwt-k8s/ (Option D's kubernetes/ mount comes in step 5)
```

If it fails:
* "Vault is not installed in the cluster": run step 1.
* "Vault does not answer": `scripts/forward.sh vault vault 8200`.

## 3. Sample apps on Option E

```bash
scripts/02-deploy-apps.sh option-e
k get vaultstaticsecret -A                      # 7 resources
k -n payments get secret payments-api-secrets
k get pods -n payments; k get pods -n orders    # Running
```

If it fails:
* A secret is missing: `k -n payments describe vaultstaticsecret payments-api` and read the Events.
* VSO errors: `k -n vault-secrets-operator-system logs deploy/vault-secrets-operator-controller-manager`.
* A pod is stuck pulling: `scripts/preload-images.sh apps`.

## 4. Tests and licence report (Option E)

```bash
scripts/03-run-tests.sh       # PASS for TC-02 to TC-06
scripts/05-scale-test.sh      # TC-07: replicas and a new microservice add no client
scripts/04-license-report.sh  # report/clients-per-app.tsv: 2 clients (payments, orders)
```

## Add a microservice (Option E)

There is no per-microservice mapping to the application. The application is the namespace:

| What | Where | Per app or per microservice |
| --- | --- | --- |
| Entity `app-<app>` with alias `<app>` on `jwt-k8s` | `vault/02-option-e-jwt.sh`, entity loop | once per app |
| `user_claim = /kubernetes.io/namespace` on every role, so every login from the namespace resolves to alias `<app>` | `vault/02-option-e-jwt.sh`, role JSON | every role |
| Role `<service>`: `bound_claims` namespace + service account, `token_policies = <app>-<service>` | `vault/02-option-e-jwt.sh` | per microservice |
| Policy `<app>-<service>` on `kv/data/poc/<app>/<service>` | `vault/01-base.sh` | per microservice |
| ServiceAccount, VaultStaticSecret, Deployment | `apps/<app>/0N-<service>.yaml` | per microservice |
| VaultAuth (role and service account) | `apps/<app>/auth-option-e.yaml` | per microservice |
| The list the scripts loop over | `apps/apps.txt` | per microservice |

`scripts/add-microservice.sh` does all of it for one service and shows that its logins land on
the app's existing entity:

```bash
scripts/add-microservice.sh payments payments-reports
# ...
# Entity for payments-reports logins: 5c1e...   Entity app-payments: 5c1e...   (same id = no new client)
```

It appends `payments payments-reports` to `apps/apps.txt`, writes `apps/payments/05-payments-reports.yaml`,
adds the VaultAuth to the three auth files, and creates the secret, policy and role in Vault. A new
application (a new namespace) is different: it needs its own entity, so add its lines to
`apps/apps.txt`, copy an app folder, and re-run `vault/02-option-e-jwt.sh`. That is one new client.

### A payments microservice in another namespace, same client

`scripts/08-cross-namespace.sh` deploys `payments-settlement` in namespace `payments-batch` and shows it
still counts as the payments client (same entity, monthly clients unchanged).

```bash
scripts/08-cross-namespace.sh          # PASS lines: same entity as payments-api, clients unchanged
scripts/08-cross-namespace.sh clean    # remove it again
```

How: on `jwt-k8s` the alias is the namespace, so a login from `payments-batch` would create a new entity
(a new client). An entity can hold only one alias per auth mount, and `app-payments` already has
`payments` on `jwt-k8s`. So the script mounts a second JWT auth, `jwt-k8s-xns` (same cluster keys),
gives `app-payments` a second alias there named `payments-batch`, and puts the `payments-settlement`
role on that mount. Vault counts an entity's aliases as one client whatever mount they use.

Trade-offs: each extra namespace of the same app needs its own mount (one alias per mount per
entity), and the platform must record which namespaces belong to which app. Alternative without a
new mount: a role on `jwt-k8s` with `user_claim = /kubernetes.io/serviceaccount/name` and a service
account named `payments` in the other namespace would hit alias `payments`, but then every service
in that namespace shares one service account, so per-microservice identity there is lost.

## Optional: CSI mounts and rotating database passwords (Option E)

Run after step 4, before cleaning up Option E.

```bash
scripts/06-csi-dynamic.sh          # CSI driver + Vault CSI provider; Postgres + database engine (local Vault)
k -n payments exec deploy/payments-ledger-csi -- ls -l /mnt/secrets   # DB_PASSWORD, SECRET_VERSION, STATIC_DB_PASSWORD
k -n payments get vaultdynamicsecret                                  # payments-ledger-db-dynamic, -db-static
k -n payments logs deploy/payments-ledger-db -c dynamic-user --tail 3 # a new Vault-created user every ~2 minutes
scripts/07-csi-dynamic-tests.sh    # TC-14 to TC-18
```

* **CSI (files, no Kubernetes Secret).** The Secrets Store CSI driver with the Vault CSI provider mounts
  `payments-ledger`'s secrets at `/mnt/secrets` and syncs no Secret. The provider logs in on the same
  `jwt-k8s` mount and role as VSO (`vaultKubernetesMountPath: jwt-k8s`), so it lands on `app-payments`:
  no extra client. The driver re-reads every 30 s, so rotations reach the files without a restart.
* **Dynamic users.** `database/creds/payments-ledger` creates a Postgres user per lease (TTL 1 min,
  max 2 min for the demo). VSO renews it, fetches a new user before max TTL, and restarts
  `payments-ledger-db`; Vault drops the old user.
* **Rotating password.** `database/static-creds/payments-ledger-static` rotates the existing user
  `ledger_static` every 60 s. VSO (`allowStaticCreds: true`) and the CSI file follow it.
* **Licence.** Neither adds a client: database users are not Vault clients, and every login is still
  the app's entity. With Kubernetes auth on the CSI provider instead, each service account would be
  its own entity (Option D numbers).
* **Enterprise only, not in this POC.** VSO's own CSI driver ("CSI protected secrets") and instant
  updates (event-driven sync, including database static roles from Enterprise 1.16) need Vault
  Enterprise. On Community the CSI path is the Vault CSI provider used here, and VSO syncs on
  `refreshAfter` / lease timing.
* The database example needs a Vault that can reach the laptop's Postgres, so it runs with
  `local-oss` / `local-ent` only; on `test-ent` / `external-ent` the CSI part runs alone.
* Run `vault/04-database.sh` again after `vault/01-base.sh`: the base script rewrites the
  `payments-payments-ledger` policy without the database paths.

## 5. Clean up Option E

Option D gets its own clean count: remove the apps, reset Vault, and configure it again.

```bash
cp -r report report-option-e       # keep the Option E report; report/ is overwritten by the next run
scripts/02-deploy-apps.sh clean    # apps, VaultAuths, synced Secrets, scale-test payments-reports, Postgres
scripts/reset-vault.sh             # empty Vault, client counts at zero
vault/01-base.sh
vault/03-option-d.sh               # Option D only needs the base policies and the kubernetes mount
k get ns payments orders           # NotFound for both
v auth list                        # token/ and kubernetes/ only
```

## 6. Option D: one client per microservice

```bash
scripts/02-deploy-apps.sh option-d          # ends with "All Secrets synced with option-d"
k get vaultauth -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,METHOD:.spec.method   # all kubernetes
k get vaultstaticsecret -A                  # 7 resources
MOUNT=kubernetes scripts/03-run-tests.sh    # TC-04b (entity per app) is skipped for Option D
scripts/04-license-report.sh                # 7 clients, one per microservice
```

If a Secret does not sync, the deploy script prints its events. Also check
`v read auth/kubernetes/role/orders-api` and
`k -n vault-secrets-operator-system logs deploy/vault-secrets-operator-controller-manager | tail`.

Reports are in `./report/`: `clients.tsv`, `clients-per-app.tsv`, `usage-per-microservice.tsv`,
plus the raw `monthly.json`, `export.jsonl` and `audit.log`.

## Clean up

```bash
scripts/99-cleanup.sh    # stops the forward and deletes the whole cluster (Vault dev data is in memory)
```
