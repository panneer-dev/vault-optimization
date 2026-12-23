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

Set `WITH_REAL_APPS=true` to also configure Vault and deploy Gitea and Keycloak (see "Optional: two real apps").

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

### KV path layout

Secrets follow `secret/<org>/<location>/<environment>/<application number>/<service>`, with the
environment before the application:

| Level | POC value | Set in |
|---|---|---|
| KV mount | `secret` | `KV_MOUNT` |
| Organisation | `testorg` | `KV_ORG` |
| Location (datacenter / region) | `us-east` (cluster 1), `us-west` (second cluster) | `KV_DC` |
| Environment | `dev` (base namespaces), `qa`, `test`, `perf` | `KV_ENV`, `scripts/09-multi-env.sh` |
| Application number | `appno1` = payments, `appno2` = orders | `apps/app-numbers.txt` |
| Service | `payments-api`, ... | `KV_LEAF=service` (default) |

Example: `secret/testorg/us-east/dev/appno1/payments-api`. The defaults are in `vault/00-env.sh`, and
the app manifests get `${KV_MOUNT}` / `${KV_PATH}` filled in when deployed.

* The path does not change the client count. Vault counts the entity that logs in (one per
  application), not paths: 2 applications are 2 clients, whatever the depth.
* `KV_LEAF=app` stops the path at the application number (`secret/testorg/us-east/dev/appno1`).
  Every microservice of the app then reads the same secret, because Vault policies cannot restrict
  single keys within one secret. Each service keeps its own role and policy, but test TC-03b's
  sibling check is skipped. Set it before `vault/01-base.sh` and keep it set for the deploy and test scripts.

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
| Policy `<app>-<service>` on `secret/data/testorg/us-east/dev/<app number>/<service>` | `vault/01-base.sh` | per microservice |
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
still counts as the payments client (same entity, monthly clients unchanged). Its secret follows the same layout:
`secret/testorg/us-east/dev/appno1/payments-settlement`.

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

## Optional: the same 2 clients across dev, qa, test and perf (Option E)

Run after step 4. The base namespaces `payments` and `orders` are the dev environment. This adds
`payments-api` and `orders-api` in `payments-qa`, `payments-test`, `payments-perf`, `orders-qa`, ...
(6 namespaces) and checks that Vault still counts **2 clients**, one per application.

```bash
scripts/09-multi-env.sh            # mounts, aliases, policies, roles, 6 namespaces, then the checks
scripts/04-license-report.sh       # one row per alias; summary counts unique clients per app
# Expected summary (Option E only):
#   application  option_E_clients  aliases_seen
#   orders       1                 orders,orders-perf,orders-qa,orders-test
#   payments     1                 payments,payments-perf,payments-qa,payments-test
#   TOTAL unique clients 2
v read -format=json identity/entity/name/app-payments | jq -r '.data.aliases[] | "\(.mount_path) \(.name)"'
```

Optional settings: `ENVS="qa"` for fewer environments, `SERVICES="payments:payments-api payments:payments-ledger orders:orders-api"`
for more services per environment.

How it maps:

| Piece | Per | Example |
|---|---|---|
| JWT auth mount | environment | `jwt-k8s` (dev, the base namespaces), `jwt-k8s-qa`, `jwt-k8s-test`, `jwt-k8s-perf` (same cluster keys) |
| Entity (the billable client) | application | `app-payments`, `app-orders`: created once in step 2 |
| Alias on the entity | application, per environment mount | `payments-qa` on `jwt-k8s-qa` -> `app-payments` |
| Role | microservice, per environment | `auth/jwt-k8s-qa/role/payments-api`, bound to namespace `payments-qa` and its service account |
| Policy and KV path | microservice, per environment | `payments-payments-api-qa` reads `secret/testorg/us-east/qa/appno1/payments-api` |

* **Why a mount per environment.** Roles use `user_claim` = namespace, so a login from `payments-qa`
  needs an alias named `payments-qa`. An entity can have only one alias per auth mount, and
  `app-payments` already has `payments` on `jwt-k8s`. On that one mount, Vault would create a new entity per
  environment namespace: 2 apps x 4 environments = 8 clients. With one mount per environment, each
  app entity gets one alias per mount, and Vault counts an entity once whichever alias logs in.
* **Isolation still holds.** The script checks that a `payments-qa` token is refused by the `perf` role
  and cannot read `secret/testorg/us-east/perf/...`.
* **Real environments.** If each environment is its own cluster, each cluster has its own JWT mount
  anyway (different signing keys), and the app entity gets one alias per cluster mount, with the same
  result. This only holds within one Vault: separate prod and non-prod Vaults count their clients separately.
* Remove it with `scripts/09-multi-env.sh clean` (also part of step 5).

## Optional: a second cluster on the same Vault: 2 locations x 4 environments = 2 clients (Option E)

Run after step 4 and, for the full picture, after `scripts/09-multi-env.sh`. A second Apple container
cluster (`vso-poc-2`, location **us-west**, control plane only, about 4 GB more memory) runs
`payments-api` (appno1) and `orders-api` (appno2) in dev (`payments`, `orders`) and in qa, test and perf
(`payments-qa`, ...), with the same namespace names as cluster 1. This follows the platform standard:
**one JWT mount per environment, trusting the clusters of every location**. No mount is added for the
second cluster. The test logs in from every location and environment and checks that Vault sees
**2 clients**, one per application.

```bash
scripts/10-second-cluster.sh check     # first: can another VM reach Vault with your VPN on? (no cluster 2 needed)
scripts/10-second-cluster.sh create    # cluster 2 with Calico and its own token issuer, VSO pointed at http://<cluster-1 node>:30820
scripts/10-second-cluster.sh test      # cluster 2's keys on every env mount, us-west roles and secrets, deploy, combined check
scripts/04-license-report.sh           # every alias of an app shares its client_id; TOTAL unique clients 2
container exec vso-poc-2 kubectl get vaultstaticsecret,secret -n payments-qa
```

Expected end of `test`:

```
Logins by location and environment (entity = billable client):
  location env   app_no  service          mount         entity
  us-east  dev   appno1  payments-api     jwt-k8s       5c1e...
  us-east  qa    appno1  payments-api     jwt-k8s-qa    5c1e...
  us-west  dev   appno1  payments-api     jwt-k8s       5c1e...
  us-west  perf  appno2  orders-api       jwt-k8s-perf  9a07...
  ...
Combined: 16 logins, 2 location(s) x 4 environment(s), 4 mount(s) -> 2 distinct entities (apps: 2)
PASS  2 locations x 4 environments = 2 clients (one per application)
```

How it maps:

| Piece | Value | Per |
|---|---|---|
| JWT mounts | `jwt-k8s` (dev), `jwt-k8s-qa`, `jwt-k8s-test`, `jwt-k8s-perf` | environment. Each holds the signing keys of both clusters |
| Namespaces | `payments`, `payments-qa`, ... | application and environment, the same name in every location |
| Aliases on `app-payments` | `payments` on `jwt-k8s`, `payments-qa` on `jwt-k8s-qa`, ... (4) | environment. Shared by both locations |
| Token issuer | cluster 1 keeps its own, cluster 2 `https://us-west.vso-poc-2.cluster.local` | location (`create` sets it) |
| Roles on each mount | `payments-api` (us-east), `payments-api-us-west` | microservice and location, bound to namespace, service account and `iss` |
| Secrets | `secret/testorg/us-east/<env>/appno1/payments-api`, `secret/testorg/us-west/<env>/appno1/payments-api` | microservice, environment and location |
| Policies | `payments-payments-api[-<env>]` (us-east), `payments-payments-api-<env>-us-west` | microservice, environment and location |
| Billable client | `app-payments` | application |

Location is enforced on the shared mount by the token issuer. Both clusters' keys are on the mount,
so the role decides: a us-west token is refused by a us-east role, and a us-east token is refused by a
us-west role. A us-west token cannot read a us-east secret. The test checks all three. It also checks
that an update of a us-west secret reaches cluster 2 only, and that the number of Option E client
entities does not change. The mounts switch from OIDC discovery to uploaded keys, because Vault cannot
reach cluster 2's API server. Settings: `CLUSTER2_DC=us-west`, `CLUSTER2_ISSUER`, `CLUSTER2_ENVS="qa test perf"`.

**VPN.** Cluster 2 reaches Vault VM to VM over Apple container's network, through a NodePort
(`vault-nodeport`, 30820) on cluster 1's node address. Run `check` first, with the VPN on as you normally
work. If it fails, run it once with the VPN off. If it passes only then, the VPN client blocks VM-to-VM traffic.
You can still run `create` and `test`: `create` skips VSO in cluster 2, and `test` runs **identity-only**.
Vault never has to reach cluster 2, because its keys are uploaded. So the script takes cluster 2's
service-account tokens, logs in from the Mac, and checks the entity and the client count. Only the
secret sync in cluster 2 is skipped. Apple container also needs macOS 26 for one VM to reach another.

Notes:
* Re-running `vault/02-option-e-jwt.sh` or `scripts/09-multi-env.sh` puts the mounts back on cluster 1's keys
  only. Run `scripts/10-second-cluster.sh test` again afterwards.
* After `scripts/reset-vault.sh`, run `scripts/10-second-cluster.sh test` again, which recreates the mounts, and
  restart VSO in cluster 2: `container exec vso-poc-2 kubectl -n vault-secrets-operator-system rollout restart deploy`.
* If cluster 2 is recreated, run `test` again, because its signing keys change.
* Remove it with `scripts/10-second-cluster.sh delete` (us-west roles, policies and secrets, cluster 2's keys on the mounts, NodePort and cluster 2), or `clean` to keep the cluster.
* With `test-ent` / `external-ent`, cluster 2's VSO uses `VAULT_ADDR_IN_CLUSTER`, like cluster 1, and no NodePort is created.

## Optional: two real apps, Gitea and Keycloak (Option E)

The sample apps only print their secrets. These two are complete open source products on their stock
images. They read plain Kubernetes Secrets and know nothing about Vault, like the vendor products the
current injector cannot support. Run this after steps 1 and 2; the sample apps can run next to them.

| App | Number | Service | Image | What it reads from Vault |
|---|---|---|---|---|
| gitea (Git server) | `appno5` | gitea-web | `docker.io/gitea/gitea:28.5.0-rootless` | database, Redis and admin passwords, encryption key |
| | | gitea-db | `docker.io/library/postgres:16-alpine` | database password |
| | | gitea-redis | `docker.io/library/redis:7.4` | Redis password |
| keycloak (login server) | `appno6` | keycloak-server | `docker.io/keycloak/keycloak:26.8.4` | database and first admin passwords |
| | | keycloak-db | `docker.io/library/postgres:16-alpine` | database password |

(`appno3` and `appno4` belong to the GitOps example.)

The cluster install prepares everything they need: `install-cluster.sh create` installs local storage
(storage class `poc-local`) and loads all images into the nodes. The nodes download nothing.

```bash
platform/apple-container/install-cluster.sh storage   # only for a cluster created before this was added
scripts/12-real-apps.sh            # Vault setup, deploy, test: ends with 26 passed, 0 failed
scripts/12-real-apps.sh restart    # writes data, replaces every pod, checks the data: 8 passed, 0 failed
scripts/12-real-apps.sh rotate     # changes the Redis and Keycloak database passwords: 9 passed, 0 failed
scripts/04-license-report.sh       # 2 more clients: gitea and keycloak
```

For a new lab, one command does step 1, the Option E part of step 2, and both real apps:

```bash
WITH_REAL_APPS=true scripts/01-create-lab.sh
```

Open them in a browser. The user is `poc-admin`; the password is in Vault:

```bash
scripts/forward.sh gitea gitea-web 3000                # http://127.0.0.1:3000
scripts/forward.sh keycloak keycloak-server 8080       # http://127.0.0.1:8080
v kv get -field=ADMIN_PASSWORD secret/testorg/us-east/dev/appno5/gitea-web
v kv get -field=ADMIN_PASSWORD secret/testorg/us-east/dev/appno6/keycloak-server
```

Good to know:
* **Shared passwords are stored twice.** Each service reads only its own path, so the database password
  is in both `gitea-web` and `gitea-db`. Change both paths together, as `rotate` does.
* **Postgres does not take a new password from its Secret** once the database exists. Change it in
  Postgres first (`ALTER ROLE`), then in Vault. Vault's database engine does both by itself
  (`scripts/06-csi-dynamic.sh`).
* **Keycloak's admin password in Vault is used only on the first start.** Later changes in Vault do not
  reach Keycloak. Gitea's admin password follows Vault each time gitea-web restarts.
* **Data is on persistent volumes** (`k get pvc -A`): one each for gitea-web, gitea-db, gitea-redis and
  keycloak-db. It survives pod restarts. Each volume is a folder on one node (`/opt/poc-local-storage`), so it
  is tied to that node and is lost with the cluster. `clean` deletes it.
* **On-prem storage:** use your cluster's own storage class: `STORAGE_CLASS=<class> scripts/12-real-apps.sh deploy`.
* **Memory:** about 0.8 GB for both apps; Keycloak uses most of it.
* **Your own registry:** mirror the images that `scripts/12-real-apps.sh images` lists (four for the apps, two for
  local storage; set `STORAGE_CLASS` to leave those two out) and keep their paths, then run
  `IMAGE_REGISTRY=registry.example.com scripts/12-real-apps.sh deploy`. There is no chart to mirror.
* Remove them with `scripts/12-real-apps.sh clean`. Do this before `scripts/reset-vault.sh`: a new Vault
  gets new passwords, which the running databases would refuse.

## 5. Clean up Option E

Option D gets its own clean count: remove the apps, reset Vault, and configure it again.

```bash
cp -r report report-option-e       # keep the Option E report; report/ is overwritten by the next run
scripts/02-deploy-apps.sh clean    # apps, VaultAuths, synced Secrets, scale-test payments-reports, Postgres
scripts/08-cross-namespace.sh clean # only if you ran the cross-namespace example
scripts/09-multi-env.sh clean      # only if you ran the qa/test/perf example
scripts/10-second-cluster.sh clean # only if you ran the second-cluster example (delete also removes cluster 2)
scripts/12-real-apps.sh clean      # only if you ran the real apps (Gitea and Keycloak)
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
