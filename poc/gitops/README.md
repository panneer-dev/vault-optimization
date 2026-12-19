# GitOps example: Option E from one inventory

This example shows Option E driven entirely from Git. Two small apps (`billing` and `catalog`), each with two microservices in `dev` and `qa`, get:

- **In Vault:** their entities, aliases, roles and policies, created by a sync script.
- **In Kubernetes:** their namespaces, service accounts, `VaultAuth` and `VaultStaticSecret` resources, created by Argo CD.

Nobody writes these by hand. The design is in the "Option E GitOps automation design" doc.

It runs on the same lab as `../option-e`. It uses its own mount (`jwt-gitops`), its own apps, and secrets under `kv/gitops/`, so it doesn't touch the Option E POC.

**Status:** not yet run on a cluster.
- The Helm chart renders and lints.
- The Vault sync logic was checked against stubbed Vault commands.
- Argo CD itself, the in-cluster Git server and the admission policy are untested.

## What's here

| Path | What it is | Who changes it in production |
| --- | --- | --- |
| `inventory/clusters/*.json` | One file per cluster: name, which Vault (`prod` or `nonprod`), region, API server | Platform team |
| `inventory/apps/*.json` | One file per app: owner, environments, microservices and the secrets each reads | App team, platform approves |
| `charts/app-secrets/` | Shared Helm chart. For each microservice: service account, `VaultAuth`, `VaultStaticSecret` per secret, plus a stand-in Deployment in the lab | Platform team |
| `argocd/` | AppProject and ApplicationSet. Every registered cluster times every app file gives one Argo CD application | Platform team |
| `policy/vaultauth-shape.yaml` | Built-in admission policy. In managed namespaces, a `VaultAuth` must use `jwt-gitops` and its own `<namespace>-<serviceAccount>` role | Platform team |
| `platform/` | Argo CD values for the offline lab, and an in-cluster Git server (the nodes can't reach GitHub) | Lab only |
| `scripts/` | Install, Vault sync, publish, check, clean | Lab only |

Names are derived, never typed twice:

| Thing | Non-prod | Prod |
| --- | --- | --- |
| Namespace | `<app>-<env>`, for example `billing-dev` | `<app>` |
| Vault entity | `app-<app>-<env>` | `app-<app>` |
| Vault role | `<namespace>-<service>` | `<namespace>-<service>` |
| Vault policy | `gitops-<namespace>-<service>` | `gitops-<namespace>-<service>` |
| Secret path | `kv/gitops/<env>/<path from the app file>` | `kv/gitops/<env>/<path from the app file>` |

## Run it

Run from `poc/gitops`, after the Option E lab exists (`../option-e/scripts/01-create-lab.sh`). It uses the same `VAULT_TARGET` profiles, the same `container exec` access, and the same image preloading from the Mac.

```bash
scripts/00-install.sh      # Argo CD, Git server, admission policy, cluster registration, ApplicationSet
scripts/10-vault-sync.sh   # Vault: jwt-gitops mount, 4 entities, 8 roles, 8 policies, sample secrets
scripts/30-check.sh        # end-to-end checks, ends with "Result: N passed, 0 failed"
```

**Expected result:** 4 Vault clients, one per app per environment (2 apps × 2 environments). The 8 roles (one per microservice per environment) add no clients.

**To see a change flow through:**
1. Edit an app file. For example, add `"uat"` to `billing.json`'s environments, or add a microservice.
2. Run `scripts/10-vault-sync.sh`. This stands in for the pipeline on merge.
3. Run `scripts/20-publish.sh`. This stands in for the merge reaching Argo CD.
4. Run `scripts/30-check.sh`.

Removing a microservice from the file prunes its role and policy in Vault and its resources in Kubernetes.

**Without Argo CD:** if Argo CD's images (from quay.io) can't be loaded, `scripts/25-apply-without-argocd.sh` renders the same chart with helm and applies it. The Vault sync and checks are the same.

**Argo CD UI:**
```bash
../option-e/scripts/forward.sh argocd argocd-server 8080 80
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```
Then open http://127.0.0.1:8080 and log in as `admin`.

**Clean up:** `scripts/99-clean.sh` removes the example. `scripts/99-clean.sh all` also removes Argo CD.

## What the checks prove

- Every app-environment's Argo CD application is Synced and Healthy, and every secret in Git is synced into its namespace.
- Two microservices of one app in one environment log in to the same entity.
- A microservice's token is refused by another microservice's role and by another app's role.
- The admission policy refuses a `VaultAuth` that points at another app's role.
- The count of active app entities equals apps × environments.

## Differences from production

- **One cluster.** The sync script takes signing keys from the cluster kubectl reaches. In production it reads every `inventory/clusters/*.json` cluster and writes the full key list (`jwt_validation_pubkeys`), or uses `jwks_pairs` if Vault can reach the clusters.
- **Git.** The in-cluster Git server stands in for your Git host. `20-publish.sh` stands in for a merged pull request.
- **Secret values.** The lab seeds sample secret values. In production, values come from the onboarding automation or the app's CI, not from personal logins (each personal login is a client).
- **Environments.** Non-prod uses one entity per environment (client mapping deck, scenario 4, Way 1). To link environments to one app identity instead, use the per-environment mount pattern in `../option-e/scripts/09-multi-env.sh`.
