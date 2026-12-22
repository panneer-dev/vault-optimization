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

## Optional: the same 2 clients across dev, qa, uat and perf (Option E)

Run after step 4. It deploys `payments-api` and `orders-api` into `payments-dev`, `payments-qa`,
`payments-uat`, `payments-perf`, `orders-dev`, ... (8 namespaces) and checks that Vault still counts
**2 clients**, one per application.

```bash
scripts/09-multi-env.sh            # mounts, aliases, policies, roles, 8 namespaces, then the checks
scripts/04-license-report.sh       # one row per alias; summary counts unique clients per app
# Expected summary (Option E only):
#   application  option_E_clients  aliases_seen
#   orders       1                 orders,orders-dev,orders-perf,orders-qa,orders-uat
#   payments     1                 payments,payments-dev,payments-perf,payments-qa,payments-uat
#   TOTAL unique clients 2
v read -format=json identity/entity/name/app-payments | jq -r '.data.aliases[] | "\(.mount_path) \(.name)"'
```

Optional settings: `ENVS="dev qa"` for fewer environments, `SERVICES="payments:payments-api payments:payments-ledger orders:orders-api"`
for more services per environment.

How it maps:

| Piece | Per | Example |
|---|---|---|
| JWT auth mount | environment | `jwt-k8s-dev`, `jwt-k8s-qa`, `jwt-k8s-uat`, `jwt-k8s-perf` (same cluster keys) |
| Entity (the billable client) | application | `app-payments`, `app-orders`: created once in step 2 |
| Alias on the entity | application, per environment mount | `payments-dev` on `jwt-k8s-dev` -> `app-payments` |
| Role | microservice, per environment | `auth/jwt-k8s-dev/role/payments-api`, bound to namespace `payments-dev` and its service account |
| Policy and KV path | microservice, per environment | `payments-payments-api-dev` reads `kv/poc/dev/payments/payments-api` |

* **Why a mount per environment.** Roles use `user_claim` = namespace, so a login from `payments-dev`
  needs an alias named `payments-dev`. An entity can have only one alias per auth mount, and
  `app-payments` already has `payments` on `jwt-k8s`. On that one mount, Vault would create a new entity per
  environment namespace: 2 apps x 4 environments = 8 clients. With one mount per environment, each
  app entity gets one alias per mount, and Vault counts an entity once whichever alias logs in.
* **Isolation still holds.** The script checks that a `payments-dev` token is refused by the `perf` role
  and cannot read `kv/poc/perf/...`.
* **Real environments.** If each environment is its own cluster, each cluster has its own JWT mount
  anyway (different signing keys), and the app entity gets one alias per cluster mount, with the same
  result. This only holds within one Vault: separate prod and non-prod Vaults count their clients separately.
* Remove it with `scripts/09-multi-env.sh clean` (also part of step 5).

## Optional: a second cluster on the same Vault (Option E)

Run after step 4. A second Apple container cluster (`vso-poc-2`, control plane only, about 4 GB more memory)
runs `payments-api` and `orders-api` in the same namespace names. Both clusters use the first cluster's
Vault, and Vault still counts **2 clients**, one per application.

```bash
scripts/10-second-cluster.sh check     # first: can another VM reach Vault with your VPN on? (no cluster 2 needed)
scripts/10-second-cluster.sh create    # cluster 2 with Calico, VSO pointed at http://<cluster-1 node>:30820
scripts/10-second-cluster.sh test      # Vault mount jwt-k8s-c2, aliases, roles, deploy, checks
scripts/04-license-report.sh           # jwt-k8s and jwt-k8s-c2 rows share each app's client_id
container exec vso-poc-2 kubectl get vaultstaticsecret,secret -n payments
```

How it maps:

| Piece | Cluster 1 | Cluster 2 |
|---|---|---|
| JWT mount | `jwt-k8s` (OIDC discovery) | `jwt-k8s-c2` (cluster 2's public keys uploaded) |
| Alias on `app-payments` | `payments` | `payments` |
| Role `payments-api` | bound to namespace `payments` + SA | same binding, on `jwt-k8s-c2` |
| Policy and secret | `payments-payments-api`, `kv/poc/payments/payments-api` | the same |

The checks: secrets sync in cluster 2, every login from either cluster lands on its app entity, and a
cluster 2 token is refused on cluster 1's mount. One KV update reaches both clusters, and the number of
Option E client entities does not change.

**VPN.** Cluster 2 reaches Vault VM to VM over Apple container's network, through a NodePort
(`vault-nodeport`, 30820) on cluster 1's node address. Run `check` first, with the VPN on as you normally
work. If it fails, run it once with the VPN off. If it passes only then, the VPN client blocks VM-to-VM traffic.
You can still run `create` and `test`: `create` skips VSO in cluster 2, and `test` runs **identity-only**.
Vault never has to reach cluster 2, because its keys are uploaded. So the script takes cluster 2's
service-account tokens, logs in from the Mac, and checks the entity and the client count. Only the
secret sync in cluster 2 is skipped. Apple container also needs macOS 26 for one VM to reach another.

Notes:
* After `scripts/reset-vault.sh`, run `scripts/10-second-cluster.sh test` again, which recreates the mount, and
  restart VSO in cluster 2: `container exec vso-poc-2 kubectl -n vault-secrets-operator-system rollout restart deploy`.
* If cluster 2 is recreated, run `test` again, because its signing keys change.
* Remove it with `scripts/10-second-cluster.sh delete` (Vault mount, NodePort and cluster 2), or `clean` to keep the cluster.
* With `test-ent` / `external-ent`, cluster 2's VSO uses `VAULT_ADDR_IN_CLUSTER`, like cluster 1, and no NodePort is created.

## 5. Clean up Option E

Option D gets its own clean count: remove the apps, reset Vault, and configure it again.

```bash
cp -r report report-option-e       # keep the Option E report; report/ is overwritten by the next run
scripts/02-deploy-apps.sh clean    # apps, VaultAuths, synced Secrets, scale-test payments-reports, Postgres
scripts/09-multi-env.sh clean      # only if you ran the dev/qa/uat/perf example
scripts/10-second-cluster.sh clean # only if you ran the second-cluster example (delete also removes cluster 2)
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
