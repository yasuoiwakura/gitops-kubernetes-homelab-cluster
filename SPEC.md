# SPEC – GitOps Repository for a Kubernetes Homelab

> **Purpose:** Technical specification – architecture, repo structure, workflows, and conventions.
> Use this to understand how the repo is organized and how to add apps or clusters.

## Goal

This repository is the **GitOps control repo** for my Kubernetes clusters
(k3s on LXC and kubeadm on a VM). ArgoCD syncs the desired state stored in Git
with the live clusters.

Principle: **"Git as single source of truth"** – changes via Git only, ArgoCD
applies them automatically.

## Cluster Overview

| Cluster / Overlay | Host | Status |
|---|---|---|
| `lain-k3s-draft` | Proxmox LXC (k3s, `203.0.113.10`) | active |
| `k8s-lain` | Proxmox VM (kubeadm, `203.0.113.11`) | active |
| `vps25` | Strato VPS (k3s + Docker Gitea) | active |
| `ki-laptop` | local laptop (AI development) | planned |

Each cluster gets its own overlay under `overlays/<cluster-name>/` and its own
ArgoCD app-of-apps directory under `argocd/<cluster-name>/`.

> `vps25` is provisioned outside this repo (Strato VPS + k3s). This repo
> manages only its Kubernetes workloads via ArgoCD.

## Repo Structure

```
k8s-apps/
├── base/                         # Cluster-neutral manifests
│   ├── uptime-kuma/
│   ├── ollama-bridge/
│   ├── gitea-runner/             # Gitea Actions runner (native job pods)
│   ├── buildkit/                 # Central BuildKit builder
│   └── gateway/                  # Gateway API Gateway resource
├── overlays/                     # Cluster-specific patches
│   ├── lain-k3s-draft/
│   │   └── uptime-kuma/
│   └── vps25/
│       ├── gitea-runner/
│       └── buildkit/
├── argocd/                       # ArgoCD Application definitions
│   ├── root.lain-k3s-draft.yaml  # Root app (app-of-apps) for the LXC cluster
│   ├── root.k8s-lain.yaml        # Root app (app-of-apps) for the VM cluster
│   ├── root.vps25.yaml           # Root app (app-of-apps) for the Strato VPS
│   ├── lain-k3s-draft/
│   │   └── uptime-kuma.yaml
│   ├── k8s-lain/
│   │   ├── ollama-bridge.yaml
│   │   └── gateway/              # Gateway API CRDs + NGF + Gateway
│   └── vps25/
│       ├── gitea-runner.yaml
│       ├── buildkit.yaml
│       ├── mittag.yaml
│       └── youtube-cleaner.yaml
├── provision/
│   ├── provision-pve-lxc.sh      # LXC provisioning (k3s, optional ArgoCD)
│   ├── default-lxc.conf          # Working generic LXC config
│   ├── example.conf              # Documented LXC template
│   ├── bootstrap/
│   │   ├── argocd.sh             # ArgoCD bootstrap for existing clusters
│   │   ├── k3s-update.sh         # Manual k3s binary update (server/agent)
│   │   └── example-argocd.conf   # Generic bootstrap config
│   └── pve/k8s-vm/               # VM provisioning (kubeadm + cloud-init)
├── templates/
│   ├── README.md                 # Decision table, placeholders, copy recipes, canonical contract
│   ├── namespaces/               # Root-app-owned Namespace template (app-owned exception) + Pod Security
│   ├── app/                      # Manifests for any container image (+ compose/.env.gitops, ArgoCD apps)
│   ├── deploy-branch/            # Optional CI: GitHub/GHCR and Gitea/BuildKit/CR workflows
│   └── secrets/                  # Registry pull/push Secrets, cross-namespace options
├── doc/
│   ├── lxc-k3s.md                # Manual LXC guide
│   ├── gitea-runner.md           # Gitea Actions runner on Kubernetes
│   └── feature-tests.md          # Manual verification checklist
├── SPEC.md
└── README.md
```

### Rationale

- **`base/<app>/`** – manifests identical across clusters (image, port, env).
- **`overlays/<cluster>/<app>/`** – per-cluster deviations (hostPath, NodePort, resources).
- **`argocd/root.<cluster>.yaml`** – the seed app-of-apps. It points at
  `argocd/<cluster>/`, so everything in that directory is deployed automatically.
- **`argocd/<cluster>/<app>.yaml`** – one ArgoCD Application per app and cluster.
- **App-owned deployments** – some apps (e.g. `mittag`) keep their `base/` and
  `overlays/` in the application repository and publish a generated `deploy`
  branch with an immutable image digest. This repo then only keeps the ArgoCD
  Application and the cluster-wide conventions.
- **`templates/`** – copy-paste starting points split by concern: root-app-owned
  Namespaces (wave `-10`, `Prune=false,Delete=false`; app-owned Namespace only
  as documented exception) and Pod Security guidance, namespace-neutral manifests for any container
  image with unambiguous placeholders (`__APP__`, `__NAMESPACE__`, `__CLUSTER__`,
  ...; plain image or app-owned, optionally with `compose.yml`/`.env.gitops`),
  optional deploy-branch CI workflows, and registry pull/push secret guidance
  (including cross-namespace options). The generated-branch contract is
  documented canonically only in `templates/README.md`.
- **Each app lives in its own namespace** (`destination.namespace: <app>`).
- **New cluster** = new overlay + new `argocd/<cluster>/` directory + root app.

## Provisioning

### LXC (k3s)

`provision/provision-pve-lxc.sh` sets up k3s idempotently (steps 0–13,
`--step N` for partial execution).

- `default-lxc.conf` – working generic config (no ArgoCD)
- `example.conf` – documented template
- `--yes` (or `I_DONT_CARE_PRIVILEGED_CONTAINERS_ARE_INSECURE=true`) accepts
  the privileged-LXC prompt for automation
- `ARGOCD_ENABLED=false` skips ArgoCD steps 7, 8 and 10–13

### VM (kubeadm + cloud-init)

`provision/pve/k8s-vm/create-k8s-vm.sh` creates a single-node cluster from a
cloud image with cloud-init vendor-data.

- `default.conf` – vanilla Kubernetes (Flannel), no ArgoCD
- `default-calico.conf` – vanilla Kubernetes with Calico (NetworkPolicy)
- `default-argocd.conf` – ArgoCD + Gateway API from the public GitHub repo
- `default-fast.conf` – same as `default-argocd.conf`, no first-boot apt upgrades
- `CNI=flannel|calico` selects the CNI; Calico enforces `NetworkPolicy`
- `ARGOCD_ENABLED=true` installs and bootstraps ArgoCD; `GATEWAY_ENABLED=true`
  includes the Gateway API/NGF apps
- Kubernetes is pinned to **1.36** (newest tested with ArgoCD 3.5)

## GitOps Workflow

1. **Developer** changes YAML in this repo (deployment, service, route, ...).
2. **Push** to Git (`git push`).
3. **ArgoCD** detects the new commit (polling or webhook).
4. **ArgoCD** applies the changes to the cluster.
5. On **drift**, ArgoCD restores the Git state (`selfHeal`).

For app-owned deployments, the image build stays in the application repo:
CI builds the image and writes the immutable digest to a generated `deploy`
branch. ArgoCD tracks that branch; the image tag is never `latest` in the
synced manifest.

## Adding a New App (Existing Cluster)

Start from [`templates/README.md`](templates/README.md): copy the manifest
skeleton from `templates/app/` (also for plain Docker images, optionally with
`compose.yml`/`.env.gitops`) and, for app-owned repositories, the matching
workflow from `templates/deploy-branch/`.

1. Create `base/<app>/`: `deployment.yaml`, `service.yaml`, `kustomization.yaml`.
2. Create `overlays/<cluster>/<app>/`: `kustomization.yaml` + `patches/`.
3. Create `argocd/<cluster>/<app>.yaml`: Application with
   `destination.namespace: <app>`.
4. Commit + push → the root app syncs → the app is deployed.

For an app-owned repository, put `base/` and `overlays/` under `deploy/` in
the app repo, let CI publish a `deploy` branch with an immutable image digest,
and point the Application at that branch/path. Keep only the Application in
this repo.

## Adding a New Cluster

1. **Provision** via LXC (`provision-pve-lxc.sh <config>`) or VM
   (`create-k8s-vm.sh <config>`). Externally provisioned clusters (such as
   `vps25`) only need ArgoCD access.
2. **ArgoCD** is installed by the provisioning when `ARGOCD_ENABLED=true`.
3. Add `argocd/<cluster>/` and a root app (`argocd/root.<cluster>.yaml`) or
   create the root app manually in the ArgoCD UI with `path: argocd/<cluster>/`.
4. Done – all apps for that cluster are deployed automatically.

## Running Notes

- The LXC path disables k3s Traefik; the VM path uses **NGINX Gateway Fabric**
  (Gateway API). Plain LXC has no ingress by default.
- `vps25` runs k3s next to a Docker-based Gitea. The runner talks directly to
  the Docker bridge endpoint (`http://172.17.0.1:3000`) and therefore needs no
  public ingress. This is single-node specific. Gitea Docker, registry storage
  and reverse-proxy changes are outside this repo.
- `youtube-cleaner` on `vps25` is app-owned: ArgoCD tracks the public GitHub
  `deploy` branch. Its upstream `ExternalSecret` is removed because External
  Secrets is not installed; the `youtube-cleaner-secrets` Secret is created
  manually. See [`doc/discord-matrix-link-cleaner.md`](doc/discord-matrix-link-cleaner.md).
- The Gitea runner uses native Kubernetes job pods (Kubernetes **1.30+**).
  Image builds use a central BuildKit daemon via the buildx remote driver; no
  Docker-in-Docker and no privileged job pods. BuildKit itself is privileged
  and isolated in its own namespace.
- Do **not** commit secrets to Git. Use sealed-secrets, external-secrets
  (Vault), or ArgoCD's `argocd-vault-plugin`.
- Pinned versions: Kubernetes **1.36**, ArgoCD chart **10.11.6** (ArgoCD 3.5.6),
  NGINX Gateway Fabric **2.8.0**, Calico **v3.33.0**.
- `lain-k3s-draft`, `k8s-lain` and `vps25` are example cluster names and can be
  renamed per installation.
