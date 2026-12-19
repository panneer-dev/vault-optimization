# Option E POC runbook: from an installed cluster to the licence report

Run every command from `poc/option-e`. Each step ends with checks, followed by what to do if a
check fails. This assumes the cluster already exists (`platform/apple-container/install-cluster.sh create`),
Vault Community in the cluster (`VAULT_TARGET=local-oss`, the default) and `KUBE_ACCESS=exec`.

Mac prerequisites: Apple container, `brew install jq helm socat`. The vault CLI is optional for
the local Vault (`brew tap hashicorp/tap && brew install hashicorp/tap/vault`); without it the
scripts run the CLI inside the `vault-0` pod.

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

## 5. Option D comparison (one client per microservice)

No separate clean-up is needed. `02-deploy-apps.sh option-d` first removes the Option E Secrets and
VaultStaticSecrets and the scale-test extra (`payments-reports`), keeps the Vault configuration,
then re-syncs every Secret with the Option D VaultAuth and waits until all 7 exist. If one does
not sync it prints that resource's events and stops.

```bash
scripts/02-deploy-apps.sh option-d          # ends with "All Secrets synced with option-d"
k get vaultauth -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,METHOD:.spec.method   # all kubernetes
k get secret -n payments; k get secret -n orders   # AGE is fresh (seconds), not left over from Option E
MOUNT=kubernetes scripts/03-run-tests.sh    # TC-04b (entity per app) is skipped for Option D
scripts/04-license-report.sh                # 7 clients on the kubernetes mount, one per microservice
```

The month's activity still holds the 2 Option E clients, so the total is 9 for the month; the report
splits clients by auth mount (jwt-k8s = Option E, kubernetes = Option D). To compare from zero,
start over with `scripts/99-cleanup.sh` and run Option D first.

Reports are in `./report/`: `clients.tsv`, `clients-per-app.tsv`, `usage-per-microservice.tsv`,
plus the raw `monthly.json`, `export.jsonl` and `audit.log`.

## Clean up

```bash
scripts/99-cleanup.sh    # stops the forward and deletes the whole cluster (Vault dev data is in memory)
```
