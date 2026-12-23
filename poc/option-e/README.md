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

Two real applications can run next to them on Option E, for 2 more clients: **Gitea** (gitea-web, gitea-db,
gitea-redis) and **Keycloak** (keycloak-server, keycloak-db), on their stock images, with data on persistent volumes. See
`scripts/12-real-apps.sh` and "Optional: two real apps" in [RUNBOOK.md](RUNBOOK.md).

## Layout

```
platform/apple-container/  laptop cluster on Apple container + Calico, container exec API tunnel
platform/local-storage/    local storage provisioner and storage class poc-local (scripts/install-storage.sh)
platform/kind/             alternative kind cluster
platform/                  OIDC discovery RBAC, Vault (Community default, Enterprise optional) and VSO helm values
config/targets/            Vault target profiles: local-oss (default), local-ent, test-ent, external-ent
vault/                     Vault setup: base (audit, counters, KV, policies), Option E (JWT), Option D
                           (Kubernetes auth locally, JWT keyed by service-account UID on external Vaults)
apps/                      per-app manifests: ServiceAccount + VaultStaticSecret + Deployment per microservice,
                           plus auth-option-e.yaml / auth-option-d.yaml (one VaultAuth per microservice)
apps/real/                 Gitea and Keycloak (scripts/12-real-apps.sh)
scripts/                   create lab, deploy apps, automated tests, scale test, licence report, cleanup
```

## Laptop cluster: Apple container + Calico

`platform/apple-container/install-cluster.sh` follows the local dev project (vks-mac-localdev,
`vksctl localcluster`): Apple container's own cluster command (kubeadm on `kindest/node`, one VM
per node) created with `--cni NONE`, then Calico from the tigera-operator chart with VXLAN and BGP
off.

### Cluster access: everything through `container exec` (`KUBE_ACCESS`)

Direct access to the API server from the Mac is blocked on corporate laptops, so by default
(`KUBE_ACCESS=exec`, `lib/kube-access.sh`) **kubectl and helm run inside the control-plane node**
through `container exec`, with the node's `/etc/kubernetes/admin.conf`. The scripts call `kubectl`
and `helm` as usual; shell functions copy any `-f`/`--values`/`--from-file` file into the node,
pass stdin only when an argument is `-`, and copy helm into the node on first use.
Source `vault/00-env.sh` to get the same `kubectl`/`helm` in your own shell.

| `KUBE_ACCESS` | kubectl and helm run | Needs |
| --- | --- | --- |
| `exec` (default) | inside the node, `container exec vso-poc kubectl ...` | Apple container only |
| `tunnel` | on the Mac, via socat on 127.0.0.1:7499 that runs `container exec` per connection | kubectl, helm, socat |
| `direct` | on the Mac, straight to the API server (also forced for `RUNTIME=kind`) | kubectl, helm |

### Port forwards (Vault API and UI)

`kubectl port-forward` needs the API server from the Mac, so with `exec` access
`scripts/forward.sh` uses the same pattern as the API tunnel, pointed at a Service: socat listens
on `127.0.0.1:<port>` and per connection runs `container exec` into the node, which connects to
the Service's ClusterIP (kube-proxy routes it). With `tunnel` or `direct` access it runs
`kubectl port-forward` in the background, as `vksctl localcluster ui` does.

```bash
scripts/forward.sh vault vault 8200          # Vault API + UI: http://127.0.0.1:8200/ui (01-create-lab starts this)
scripts/forward.sh vault vault 8200 --stop
scripts/forward.sh --list
```

Restart forwards after the Mac sleeps. If even a loopback listener is blocked, run the Vault CLI
in the pod instead: `kubectl -n vault exec -i vault-0 -- vault <command>`.

### No internet inside the node

The node VMs cannot reach the internet (only the Mac can), so nothing is downloaded inside a node.
`lib/node-offline.sh` fetches everything on the Mac and copies it in:

| What | How |
| --- | --- |
| helm binary | downloaded on the Mac from get.helm.sh into `~/.vso-poc/cache`, copied into every node with `container exec -i` |
| Helm charts | `helm repo add` / `helm pull` run on the Mac; the `.tgz` is copied into the node and installed from the file |
| Images | every image is pulled on the Mac (`container image pull`), saved and imported into each node with `ctr -n k8s.io images import` **before** the chart or manifest that uses it is applied: Calico (operator plus the images it deploys, listed by `operator --print-images=list`), Vault (Community or Enterprise), VSO, busybox, Redis, the local storage provisioner, and the Gitea, Keycloak and Postgres images. Chart images come from `helm template` with the POC values, app images from the manifests. Pull policies are `IfNotPresent`, so kubelet uses the imported copy. |
| Safety net | the cluster uses `--shared-image-store`, and an image relay runs during create, lab and deploy: a pod stuck in `ErrImagePull`/`ImagePullBackOff` gets its image pulled on the Mac and loaded, and the pod is recreated |

```bash
scripts/preload-images.sh list        # every image the POC needs
scripts/preload-images.sh             # pre-stage all of them (calico, vault, vso, apps); safe to re-run
platform/apple-container/install-cluster.sh load-image busybox:1.36   # load one more image
platform/apple-container/install-cluster.sh images --watch            # relay stuck images (log: ~/.vso-poc/run/relay.log)
```

Images already in a node are skipped. Set `PRELOAD_IMAGES=false` or `IMAGE_RELAY=never` to turn
either off, or `SHARED_IMAGE_STORE=false` if your container version lacks the flag. If the Mac
itself needs a proxy, export `HTTPS_PROXY` before running.

### Create the cluster

```bash
brew install socat jq helm                      # helm runs on the Mac to pull charts; plus Apple container >= 1.7.1 (macOS 26 for workers)
brew tap hashicorp/tap && brew install hashicorp/tap/vault   # vault CLI (not in Homebrew core); optional for the local Vault:
                                                # without it the scripts run the CLI inside the vault-0 pod
platform/apple-container/install-cluster.sh kernel   # once per Mac: node kernel with VXLAN for Calico
platform/apple-container/install-cluster.sh create   # cluster vso-poc + Calico + local storage (kubectl/helm inside the node)
KUBE_ACCESS=tunnel platform/apple-container/install-cluster.sh create   # alternative: kubectl on the Mac via the tunnel
```

## Vault targets

Pick the Vault with `VAULT_TARGET`; every script reads `config/targets/$VAULT_TARGET.env`.
Values already exported in your shell win over the profile.

| `VAULT_TARGET` | Phase | Vault | Who changes Vault config | JWT keys | Option D method |
| --- | --- | --- | --- | --- | --- |
| `local-oss` (default) | 1, laptop | Community, dev mode in the cluster | POC scripts (root token) | OIDC discovery in-cluster | Kubernetes auth |
| `local-ent` | optional | Enterprise, dev mode in the cluster (`VAULT_LICENSE`) | POC scripts | OIDC discovery in-cluster | Kubernetes auth |
| `test-ent` | 2 | Test Enterprise run by platform engineering, own Vault namespace | POC scripts, inside `VAULT_NAMESPACE` | cluster JWKS uploaded as PEM | JWT keyed by SA UID |
| `external-ent` | 3 | External shared Enterprise | Platform team: scripts print the changes (`DRY_RUN`) | cluster JWKS uploaded as PEM | JWT keyed by SA UID |

Switching to the test Enterprise Vault:

```bash
vi config/targets/test-ent.env          # VAULT_ADDR, VAULT_ADDR_IN_CLUSTER, VAULT_NAMESPACE, VAULT_CACERT
export VAULT_TARGET=test-ent
vault login -method=oidc                # your own token; see the profile for the rights it needs
scripts/01-create-lab.sh                # cluster + VSO pointed at the test Vault (no in-cluster Vault)
vault/01-base.sh && vault/02-option-e-jwt.sh   # Option E only; vault/03-option-d.sh later, for the comparison
scripts/02-deploy-apps.sh option-e      # VaultAuth objects get spec.namespace = VAULT_NAMESPACE
```

For `external-ent`, run the `vault/` scripts to print the exact Vault changes, hand them to the
platform team's onboarding, then deploy and test as above. On external Vaults:

* Vault cannot reach the laptop cluster, so the JWT mounts trust the cluster's JWKS as PEM keys
  (`vault/jwks-to-pem.py`). Re-run `vault/02-option-e-jwt.sh` (and `vault/03-option-d.sh` if you run Option D) after
  recreating the cluster, because its signing key changes.
* Option D uses a JWT mount `jwt-k8s-svc` with `user_claim` = service-account UID instead of
  Kubernetes auth, because Vault cannot call the cluster's TokenReview. The licence effect is the
  same: one client per microservice.
* The report reads counters from the root namespace and filters the export to `VAULT_NAMESPACE`.
  The audit log (part C) needs an extract from the platform team in `AUDIT_LOG_FILE`.
* Pods must reach `VAULT_ADDR_IN_CLUSTER`; check VPN and firewall paths from the node VMs.
* The vault CLI talks to the external Vault from the Mac; only cluster access goes through `container exec`.

## Run it

Step by step, with a check after each step and what to do if it fails: **[RUNBOOK.md](RUNBOOK.md)**.
It also covers adding a microservice (`scripts/add-microservice.sh`) and the optional CSI mount and
dynamic / rotating database password examples (`scripts/06-csi-dynamic.sh`, `scripts/07-csi-dynamic-tests.sh`).
It also shows a payments microservice in another namespace counting as the same client
(`scripts/08-cross-namespace.sh`), the same 2 application clients across dev, qa, test and perf (`scripts/09-multi-env.sh`),
and across a second cluster (us-west) on the same Vault (`scripts/10-second-cluster.sh`).
To demo it, `scripts/11-demo-walkthrough.sh` walks from organisation and environments to entities,
calls and the client count, printing each command before it runs (`NO_PAUSE=1` to run straight through).

Vault Community (OSS) in dev mode is the default; no licence is needed. Do not run against a
production Vault: POC clients count toward that Vault's licence.

```bash
scripts/01-create-lab.sh                       # Apple container cluster + Vault CE (dev) + VSO + forward 8200
#   RUNTIME=kind scripts/01-create-lab.sh       # kind instead of Apple container
#   VAULT_TARGET=test-ent scripts/01-create-lab.sh   # see Vault targets
vault/01-base.sh                               # audit log, client counting (enabled explicitly), KV, policies
vault/02-option-e-jwt.sh                       # JWT mount, 1 entity per app, 1 role per microservice

scripts/02-deploy-apps.sh option-e             # deploy both apps on Option E
scripts/03-run-tests.sh                        # TC-02..TC-06
scripts/05-scale-test.sh                       # TC-07: replicas + new microservice add no client
scripts/04-license-report.sh                   # TC-08 + TC-10 (per app, per microservice usage)

# Option D comparison, counted from zero (see RUNBOOK.md steps 5 and 6)
cp -r report report-option-e
scripts/02-deploy-apps.sh clean && scripts/reset-vault.sh
vault/01-base.sh && vault/03-option-d.sh       # Option D mount, 1 entity per microservice
scripts/02-deploy-apps.sh option-d
MOUNT=kubernetes scripts/03-run-tests.sh       # same checks on Option D (jwt-k8s-svc on external Vaults)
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
  microservice's policy (`<app>-<service>` reading `secret/data/testorg/us-east/dev/<app number>/<service>`; layout in RUNBOOK.md, "KV path layout").
* `claim_mappings` copies the service account name into token metadata, so the audit log still
  shows logins and reads **per microservice** for visibility and chargeback.

Option D uses Kubernetes auth with `alias_name_source=serviceaccount_uid`, so every service
account becomes its own entity: one client per microservice.

The step-by-step guide with test cases and expected results is the "Option E POC guide" doc.
