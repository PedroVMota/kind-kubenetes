# kind-platform — a self-hosted local Kubernetes platform on `kind`

A complete, runnable Infrastructure-as-Code repo that stands up a local
Kubernetes platform on [`kind`](https://kind.sigs.k8s.io/) with:

- **Istio** service mesh + a single internal ingress **Gateway** (the only ingress)
- A **DNS server with a web dashboard** (Technitium)
- **ArgoCD** for GitOps, pulling from an **external Gitea** that already runs as a
  separate Docker container *outside* the cluster
- A reusable **base Helm chart** for in-house apps
- A **Makefile** as the single entry point, driving **bash** scripts

Everything is reachable from the host via `*.local` domains. **Gitea is not
deployed by this project** — it is pre-existing external infrastructure that the
platform *integrates with*.

---

## Configuration — adapt it to YOUR machine (`.env`)

You almost certainly do **not** have the exact same Gitea container name,
domain, ports or network as the defaults. **You never edit `config.env`** (it is
just defaults + derived URLs). Instead, copy the template and override only what
differs:

```bash
cp .env.example .env
$EDITOR .env          # set GITEA_CONTAINER_NAME, GITEA_HOST_DOMAIN, ports,
                      # KIND_NETWORK, GITEA_TOKEN, ... — uncomment what you change
```

Load order (used identically by `lib/lib.sh` and the `Makefile`):

```
.env   ->   .env.local   ->   config.env
(yours)     (your secrets)     (defaults + derived URLs)
```

`.env` and `.env.local` are **git-ignored** and always win; `config.env` only
fills the gaps via `${VAR:-default}`, and recomputes derived values
(`GITEA_URL_HOST`, `GITEA_REPO_URL`, ...) from whatever you set. Every variable
in `.env.example` is overridable — Gitea connection, repo/org/user, credentials,
resolution mode, kind network, domains, versions.

## Assumptions (all overridable in `.env`)

1. **Gitea is already running** and reachable from the host at
   `http://gitae.docker.local:8001` (reverse-proxy port `8001`, internal HTTP
   `3000`, SSH `222`). The host already resolves `gitae.docker.local` (e.g. via
   its own `/etc/hosts` or Docker DNS); this project does **not** manage that
   entry. **Different setup? Set `GITEA_HOST_DOMAIN`, `GITEA_HTTP_PORT_HOST`,
   `GITEA_SCHEME`, etc. in `.env`.**
2. The Gitea container is named **`gitea`** and the kind Docker network is
   **`kind`** — override `GITEA_CONTAINER_NAME` / `KIND_NETWORK` in `.env`.
3. You provide a **Gitea API token** via `GITEA_TOKEN` (preferred) or a password
   via `GITEA_PASSWORD`, set in `.env` / `.env.local` (or exported in your
   shell). Owner account defaults to `gitea_admin` (`GITEA_USER`).
4. **Resolution mode is `host-gateway`** by default: pods resolve
   `gitae.docker.local` to the kind network gateway (the host), reaching the
   `:8001` reverse proxy. The `container` mode (connect Gitea to the kind
   network, reach internal `:3000`) is documented as an alternative.
5. The kind ingress is exposed by mapping host **80/443** to Istio NodePorts
   **30080/30443**. Istio is the **only** ingress (kind ships none).
6. Pinned versions: Kubernetes `v1.31.2`, Istio `1.24.2`, ArgoCD chart `7.7.11`,
   Kiali chart `2.4.0`, Technitium `13.4.2`. All in `config.env`.
7. New app hostnames (e.g. `whoami.local`) are added to `hosts/entries` +
   `make hosts`, **or** you point your host resolver at the in-cluster DNS. The
   default managed `/etc/hosts` block intentionally contains only
   `argocd.local`, `dns.local`, `istio.local`.
8. `make commit`/`make push` push to the **external Gitea** remote named
   `gitea` (the GitHub `origin` remote, if any, is left untouched).

---

## Architecture

### Two lifecycle layers (kept distinct in the Makefile)

`kind` has no host-level install — the "cluster" is just Docker containers — so
install/uninstall map to cluster create/delete:

| Layer        | Meaning                              | Targets                    |
|--------------|--------------------------------------|----------------------------|
| **SUBSTRATE**| the kind cluster itself              | `install` / `uninstall`    |
| **PLATFORM** | the workloads running on the cluster | `up` / `down` / `reset` / `purge` |

### Two-phase bootstrap (do **not** GitOps the foundation)

```
Phase 0  (imperative, shell + make, cli/)
   kind create  →  wire cross-network reachability to external Gitea
   →  Istio (+ internal Gateway)  →  DNS server
   →  verify Gitea + create repo via API + push IaC  →  ArgoCD (with repo creds)

Phase 1  (declarative, ArgoCD, gitops/)
   ArgoCD syncs all remaining apps from the EXTERNAL Gitea via an
   ApplicationSet (app-of-apps). It then re-adopts/self-manages the foundation
   where practical.
```

### File tree

```
.
├── Makefile                     # single entry point
├── README.md                    # this file
├── config.env                   # DEFAULTS + derived values (don't edit; override via .env)
├── .env.example                 # copy to .env (git-ignored) to override anything per-machine
├── lib/
│   └── lib.sh                   # shared bash: logging, kube waits, hosts, gitea api, net wiring
├── cluster/                     # kind SUBSTRATE lifecycle
│   ├── create.sh                # kind create + connect to Gitea network + CoreDNS patch
│   ├── delete.sh                # kind delete
│   └── kind-config.yaml         # node image, workers, extraPortMappings 80/443
├── hosts/
│   └── entries                  # managed *.local -> 127.0.0.1 (argocd/dns/istio only)
├── charts/
│   └── base-app/                # reusable base Helm chart for in-house apps
├── bootstrap/
│   ├── bootstrap.sh             # orchestrates Phase 0 then hands off to ArgoCD
│   └── teardown.sh              # removes the platform, keeps the cluster
├── cli/                         # FOUNDATION apps deployed imperatively (Phase 0)
│   ├── istio/         { init.sh, gateway.yaml, values.yaml }
│   ├── dns/           { init.sh, values.yaml, manifests.yaml }
│   ├── gitea-external/{ init.sh }   # verify Gitea, create repo, add ArgoCD repo secret
│   └── argocd/        { init.sh, values.yaml }
└── gitops/                      # ArgoCD-managed apps (Phase 1); pushed to external Gitea
    ├── root-app.yaml            # ApplicationSet pointing at gitops/apps/*
    └── apps/
        └── whoami/ { application.yaml, init.sh, values.yaml }
```

### Addressing models (kept separate)

| Path                    | How it works                                                                 |
|-------------------------|------------------------------------------------------------------------------|
| Platform host access    | `<svc>.local` → 127.0.0.1 (`/etc/hosts`) → kind extraPortMapping (80/443) → Istio ingress → VirtualService → Service |
| External Gitea access   | `http://gitae.docker.local:8001` (pre-existing; **not** managed here)         |
| Service-to-service      | Istio mesh, in-cluster names (`*.svc.cluster.local`)                          |

| Domain                 | Purpose                       | Managed here? |
|------------------------|-------------------------------|---------------|
| `argocd.local`         | ArgoCD UI                     | yes (`/etc/hosts`) |
| `dns.local`            | DNS dashboard (Technitium)    | yes |
| `istio.local`          | Kiali (if enabled)            | yes |
| `gitae.docker.local`   | **External** Gitea            | **no** |

---

## Cross-network reachability to the external Gitea (the hard part)

A pod inside kind **cannot** reach `gitae.docker.local:8001` by default:
the name resolves to the host, and kind nodes live on an isolated Docker
network. We solve **both halves** in `cluster/create.sh` →
`wire_gitea_reachability` (in `lib/lib.sh`):

1. **Network path.**
   - `host-gateway` mode (default): the kind nodes already reach the host via
     the kind network **gateway**; the Gitea reverse proxy on host port `8001`
     is reachable through it. We compute the gateway with
     `docker network inspect <kind-network>`.
   - `container` mode (alternative): we
     `docker network connect <kind-network> <gitea-container>` so the kind nodes
     can route directly to the Gitea container's IP (then you reach the
     **internal** port `3000`).
2. **Name resolution inside the cluster.** We patch the **CoreDNS** ConfigMap,
   injecting an idempotent, marker-guarded `hosts { … }` block so
   `gitae.docker.local` resolves to the chosen target IP from inside every pod,
   then roll CoreDNS.

ArgoCD's `repoURL` and all in-cluster git access then use:

```
http://gitae.docker.local:8001/platform/kind-platform.git
```

`KIND_NETWORK`, `GITEA_CONTAINER_NAME`, and `GITEA_RESOLUTION_MODE` are all
configurable in `config.env`. The classic
`--add-host=host.docker.internal:host-gateway` trick is the conceptual
equivalent of our `host-gateway` mode (see Troubleshooting).

---

## Prerequisites

On the host you need: **Docker**, **GNU make**, **kind**, **kubectl**,
**helm v3**, **istioctl** (matching `ISTIO_VERSION`), **curl**, **envsubst**
(from `gettext`), **git**. And the **external Gitea container already running**
at `http://gitae.docker.local:8001`.

```bash
istioctl version --remote=false   # should report 1.24.2
kind version && kubectl version --client && helm version
```

---

## Quickstart

```bash
# 0) adapt to your machine: copy the template, set Gitea conn + credentials
cp .env.example .env
$EDITOR .env          # at minimum set GITEA_TOKEN; override the Gitea
                      # container/domain/ports/network if yours differ

# 1) write platform domains to /etc/hosts (sudo)
make hosts

# 2) create the kind cluster + wire reachability to the external Gitea
make install

# 3) bring up the whole platform (Phase 0 + Phase 1)
make up

# 4) check everything
make status
kubectl -n argocd get applications -w
```

Then open:

- ArgoCD  → http://argocd.local  (`admin` / `make password`)
- DNS     → http://dns.local     (admin pw: see below)
- Kiali   → http://istio.local

DNS dashboard password:
```bash
kubectl -n dns get secret technitium-admin -o jsonpath='{.data.password}' | base64 -d; echo
```

---

## The git → external-Gitea → ArgoCD flow

```
edit IaC  →  make commit MSG="..."  →  make push  →  external Gitea
                                                         │
                                       ArgoCD ApplicationSet (root-app)
                                                         │  pulls repoURL
                                                         ▼
                                         renders + syncs into the cluster
```

- `make git-init` — initializes the repo (if no `.git`), creates the remote repo
  via the Gitea API if missing, and sets the `gitea` remote to
  `http://gitae.docker.local:8001/platform/kind-platform.git`. SSH alternative:
  `ssh://git@gitae.docker.local:222/platform/kind-platform.git`.
- `make commit MSG="..."` — `git add -A` + commit.
- `make push` — pushes the current branch to the external Gitea; ArgoCD
  reconciles within its sync interval.

`bootstrap.sh` performs the first init/commit/push for you during `make up`.

---

## Adding / removing an app (GitOps)

The root **ApplicationSet** (`gitops/root-app.yaml`) uses a **Git directory
generator** over `gitops/apps/*`. For each folder it renders the in-repo
`charts/base-app` chart with that folder's `values.yaml` (multi-source).

**Add an app:**
```bash
cp -r gitops/apps/whoami gitops/apps/myapp
$EDITOR gitops/apps/myapp/values.yaml      # set nameOverride, image, virtualService.host
echo "127.0.0.1   myapp.local" >> hosts/entries && make hosts
make commit MSG="add myapp" && make push
```
ArgoCD auto-discovers the folder and deploys it — no further manual steps.

**Remove an app:** delete its folder, `make commit && make push`. ArgoCD
prunes it (`prune: true`).

Apps with their own upstream chart (like Istio/ArgoCD/DNS here) reference the
upstream chart + a values override instead of `base-app`.

### init.sh contract (identical everywhere)

- starts `set -euo pipefail`, sources `lib/lib.sh`, idempotent
- handles **only** imperative prereqs (namespaces, `istio-injection` label,
  secrets, CRDs, repo/registry registration) — never deploys a GitOps workload
- logs to `$REPO_ROOT/<app-name>.init.log` while echoing to stdout
- exits non-zero with a clear message on failure

---

## Lifecycle reference (`make help`)

| Target        | Layer     | Does                                                        |
|---------------|-----------|------------------------------------------------------------|
| `install`     | substrate | create kind cluster + wire Gitea reachability + CoreDNS    |
| `uninstall`   | substrate | delete kind cluster                                        |
| `up`          | platform  | ensure cluster, Phase 0 + Phase 1, wait Healthy/Synced     |
| `down`        | platform  | remove platform, keep cluster                              |
| `reset`       | platform  | `down` then `up`                                           |
| `purge`       | platform  | `down` then `uninstall`                                    |
| `hosts`       | host DNS  | write managed `*.local` block (**sudo**)                   |
| `unhosts`     | host DNS  | remove managed block (**sudo**)                            |
| `status`      | ops       | cluster + mesh + ArgoCD status + Gitea reachability        |
| `ui-argocd`   | ops       | open / port-forward ArgoCD                                 |
| `ui-dns`      | ops       | open / port-forward DNS dashboard                          |
| `password`    | ops       | print initial ArgoCD admin password                       |
| `git-init`    | git       | init repo + set external Gitea remote (create repo if missing) |
| `commit`      | git       | `MSG="..."` add + commit                                   |
| `push`        | git       | push current branch to external Gitea                     |

**sudo** is required only for `hosts`/`unhosts`. **Docker access** is required
for `install`/`uninstall`/`up` (kind + network wiring).

The external Gitea is **never** modified or destroyed by any teardown target.

---

## Troubleshooting

**kind ↔ external Gitea reachability fails**
- `make status` shows host reachability. For in-cluster:
  ```bash
  kubectl run t --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- \
    curl -v http://gitae.docker.local:8001/api/v1/version
  ```
- In `host-gateway` mode, confirm the Gitea reverse proxy binds an interface
  reachable from containers (e.g. `0.0.0.0:8001`, not `127.0.0.1:8001`).
- Try `container` mode: set `GITEA_RESOLUTION_MODE=container` and
  `GITEA_HTTP_PORT_HOST=3000` in `.env`, then re-run `make install`.

**CoreDNS not resolving `gitae.docker.local`**
- Inspect the patched Corefile:
  ```bash
  kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'
  ```
  Look for the `# BEGIN gitea-hosts` block. Re-run `make install` to re-patch.
- Test resolution:
  ```bash
  kubectl run d --rm -i --restart=Never --image=busybox:1.36 -- \
    nslookup gitae.docker.local
  ```

**`host.docker.internal` fallback**
- If your Docker setup exposes `host.docker.internal`, you can instead set the
  CoreDNS target to that name's address / use
  `--add-host=host.docker.internal:host-gateway` on the kind nodes. The default
  `host-gateway` mode already implements the equivalent gateway routing.

**DNS / hosts issues on the host**
- `make hosts` needs `sudo`. Verify with `grep kind-platform /etc/hosts`.
- New app domains need their own `hosts/entries` line + `make hosts`.

**repoURL credentials secret**
- ArgoCD shows "authentication required" / "repository not accessible":
  ```bash
  kubectl -n argocd get secret gitea-repo -o yaml
  ```
  Re-run `bash cli/gitea-external/init.sh` after exporting a valid
  `GITEA_TOKEN`. The secret must carry the label
  `argocd.argoproj.io/secret-type=repository` and a `url` matching `repoURL`.

**Istio ingress not answering on :80/:443**
- Confirm NodePorts match kind mappings:
  `kubectl -n istio-system get svc istio-ingressgateway` should show
  `30080`/`30443`. These must equal `ISTIO_HTTP_NODEPORT`/`ISTIO_HTTPS_NODEPORT`
  and the `extraPortMappings` in `cluster/kind-config.yaml`.

**Logs** — every `init.sh` writes `<app-name>.init.log` to the repo root.

---

## Security notes

- No secrets are committed. `GITEA_TOKEN`/`GITEA_PASSWORD` come from the
  environment or the git-ignored `.env` / `.env.local` (`.env.example` is the
  committed, secret-free template). The Technitium admin password is
  generated into a cluster Secret. The ArgoCD repo credential is stored only as
  a cluster Secret. For production, adopt sealed-secrets / external-secrets.
- Push credentials are embedded only in the local `gitea` remote URL (kept out
  of git history); rotate the token as needed.
