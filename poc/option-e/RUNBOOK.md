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
vault/03-option-d.sh      # ends with 7 roles on kubernetes
v auth list               # shows jwt-k8s/ and kubernetes/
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

## 5. Clean up Option E

Option D gets its own clean count: remove the apps, reset Vault, and configure it again.

```bash
cp -r report report-option-e       # keep the Option E report; report/ is overwritten by the next run
scripts/02-deploy-apps.sh clean    # apps, VaultAuths, synced Secrets and the scale-test payments-reports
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
