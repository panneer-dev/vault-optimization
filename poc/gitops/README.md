# GitOps example: Option E from one inventory

This example shows Option E driven entirely from Git. Two small apps (`billing` and `catalog`), each with two microservices in `dev`, `qa`, `test` and `perf`, in two locations (`us-east` and `us-west`), get:

- **In Vault:** their entities, aliases, roles and policies, created by a sync script.
- **In Kubernetes:** their namespaces, service accounts, `VaultAuth` and `VaultStaticSecret` resources, created by Argo CD.

Nobody writes these by hand. The design is in the "Option E GitOps automation design" doc.

It follows the platform's layout: secrets at `secret/testorg/<location>/<env>/<app>/<service>`, and each app's environments linked to its one Vault identity, so **2 apps stay 2 clients** across both locations and all four environments.

It runs on the same lab as `../option-e`. It uses its own mounts (`jwt-gitops-<env>`) and its own apps, so it doesn't touch the Option E POC. The path layout is the POC's (`vault/00-env.sh`, `KV_LEAF=service`). The POC's apps are payments (`appno1`) and orders (`appno2`); this example's are billing (`appno3`) and catalog (`appno4`), so the two never share an entity or a secret path.

**Status:** not yet run on a cluster.
- The Helm chart renders and lints.
- The Vault sync logic was checked against stubbed Vault commands: 2 entities, 8 aliases, 32 roles for 2 apps × 2 locations × 4 environments.
- Argo CD itself, the in-cluster Git server and the admission policy are untested.

## What's here

| Path | What it is | Who changes it in production |
| --- | --- | --- |
| `inventory/clusters/*.json` | One file per cluster: name, which Vault (`prod` or `nonprod`), location, API server, token issuer. `west-placeholder.json` stands in for a us-west cluster: it isn't registered with Argo CD and only makes the sync create us-west roles | Platform team |
| `inventory/apps/*.json` | One file per app: application number, owner, environments, microservices | App team, platform approves |
| `charts/app-secrets/` | Shared Helm chart. For each microservice: service account, `VaultAuth`, `VaultStaticSecret` per secret, plus a stand-in Deployment in the lab | Platform team |
| `argocd/` | AppProject and ApplicationSet. Every registered cluster times every app file gives one Argo CD application | Platform team |
| `policy/vaultauth-shape.yaml` | Built-in admission policy. In managed namespaces, a `VaultAuth` must use its environment's mount and its own `<location>-<namespace>-<serviceAccount>` role | Platform team |
| `platform/` | Argo CD values for the offline lab, and an in-cluster Git server (the nodes can't reach GitHub) | Lab only |
| `scripts/` | Install, Vault sync, publish, check, clean | Lab only |

Names are derived, never typed twice:

| Thing | Non-prod | Prod |
| --- | --- | --- |
| Namespace | `<app>-<env>`, for example `billing-dev`, the same in every location | `<app>` |
| JWT mount (entrance) | `jwt-gitops-<env>`, one per environment, each trusting every non-prod cluster | `jwt-gitops`, shared by every prod cluster |
| Vault entity | `app-<app>`, one per app, with an alias on each environment's mount | `app-<app>` |
| Vault role | `<location>-<namespace>-<service>`, bound to the namespace, service account and that location's token issuers | same |
| Vault policy | `gitops-<location>-<namespace>-<service>` | same |
| Secret path | `secret/testorg/<location>/<env>/<app number>/<service>`, read into the Kubernetes Secret `<service>-secrets` | `secret/testorg/<location>/prod/<app number>/<service>` |

Why one mount per environment: a Vault entity can hold only one alias per mount. To link dev, qa, test and perf to one app identity, each environment logs in through its own mount, and the app's entity holds one alias on each. Logins through any of them count as one client.

## Run it

Run from `poc/gitops`, after the Option E lab exists (`../option-e/scripts/01-create-lab.sh`). It uses the same `VAULT_TARGET` profiles, the same `container exec` access, and the same image preloading from the Mac.

```bash
scripts/00-install.sh      # Argo CD, Git server, admission policy, cluster registration, ApplicationSet
scripts/10-vault-sync.sh   # Vault: 4 environment mounts, 2 entities with 4 aliases each, 32 roles and policies, sample secrets
scripts/30-check.sh        # end-to-end checks, ends with "Result: N passed, 0 failed"
```

**Expected result:** 2 Vault clients, one per app, across 2 locations and 4 environments. The 32 roles (one per microservice per location and environment) add no clients.

**To see a change flow through:**
1. Edit an app file. For example, add `"uat"` to `billing.json`'s environments (a new `jwt-gitops-uat` mount and alias, still one client), or add a microservice.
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
- The same app in a second environment logs in through that environment's mount and lands on the same entity: environments are linked.
- A dev token is refused by the qa role, a microservice's token by another microservice's role and by another app's role.
- A us-east token is refused by the us-west role (location bound by token issuer).
- The admission policy refuses a `VaultAuth` that points at another app's role.
- The count of active app entities equals the number of apps.

## Differences from production

- **One cluster.** The sync script takes signing keys from the cluster kubectl reaches. In production it reads every `inventory/clusters/*.json` cluster and writes the full key list (`jwt_validation_pubkeys`) to every environment mount, or uses `jwks_pairs` if Vault can reach the clusters. It also leaves the mount's `bound_issuer` unset, since it takes one value; each role binds its own location's issuers instead.
- **Distinct issuers.** The location gate binds each role to the `iss` claim, so every cluster needs its own service-account issuer (kube-apiserver `--service-account-issuer`). Clusters left on the default `https://kubernetes.default.svc.cluster.local` can't be told apart; the POC (PR 24) makes the same point.
- **One location.** us-west is a placeholder cluster file, so its roles exist but no real us-west pod logs in. The real check is the POC's second cluster (PR 20).
- **Git.** The in-cluster Git server stands in for your Git host. `20-publish.sh` stands in for a merged pull request.
- **Secret values.** The lab seeds sample secret values. In production, values come from the onboarding automation or the app's CI, not from personal logins (each personal login is a client).
- **Environments.** Non-prod links every environment to the app's one entity (client mapping deck, scenario 4, Way 2), the same pattern as `../option-e/scripts/09-multi-env.sh`.
