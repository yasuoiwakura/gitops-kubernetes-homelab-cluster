# k8s-apps – Homelab GitOps on Proxmox VE

> GitOps-driven Kubernetes clusters on Proxmox VE using k3s/kubeadm, Kustomize, and ArgoCD.

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/license/mit)
[![Platform](https://img.shields.io/badge/Platform-Proxmox%20VE-orange.svg)](https://www.proxmox.com/)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-v1.36-blue.svg)](https://kubernetes.io/)
[![ArgoCD](https://img.shields.io/badge/ArgoCD-GitOps-brightgreen.svg)](https://argo-cd.readthedocs.io/)

This is a selective export of a private productive Kubernetes GitOps HomeLab repo.
It features
- sanitized example configurations and
- re-usable spinoffs (provision/migration/bootstrap scripts)
- curated retrospectives in [`doc/lessons/`](doc/lessons/)

Updates are exported with a delay, plus docs vs. code might be out of sync.
Feel free to ask if you need to use or understand parts of it.

## Quick Start

### Option 1: LXC (k3s)

```bash
# Clone and provision a k3s cluster on PVE LXC
git clone https://github.com/your-user/k8s-apps.git
cd k8s-apps/provision
./provision-pve-lxc.sh default-lxc.conf
# privileged LXC: answer the y/N prompt, or use --yes for automation
```

### Option 2: VM (kubeadm + cloud-init)

```bash
# Upload to Proxmox host and create K8s VM
scp provision/pve/k8s-vm/create-k8s-vm.sh \
    provision/pve/k8s-vm/k8s-cloud-init.yaml \
    provision/pve/k8s-vm/default*.conf \
    root@proxmox-host:/root/
ssh root@proxmox-host "./create-k8s-vm.sh default.conf"

# Calico CNI for NetworkPolicy testing
ssh root@proxmox-host "./create-k8s-vm.sh default-calico.conf"

# Full GitOps (ArgoCD + Gateway API) from the public GitHub repo
ssh root@proxmox-host "./create-k8s-vm.sh default-argocd.conf"
```

## Architecture

```
k8s-apps/
├── base/                         # Kustomize manifests (cluster-neutral)
│   ├── uptime-kuma/
│   ├── ollama-bridge/
│   ├── gitea-runner/             # Gitea Actions runner (native job pods)
│   ├── buildkit/                 # Central BuildKit builder
│   └── gateway/                  # Gateway API Gateway resource
├── overlays/                     # Cluster-specific patches
│   ├── lain-k3s-draft/
│   └── vps25/                    # Strato VPS (k3s + Docker Gitea)
├── argocd/                       # ArgoCD Application definitions
│   ├── root.vps25.yaml           # Root app for the Strato VPS
│   ├── lain-k3s-draft/           # k3s cluster
│   ├── k8s-lain/                 # kubeadm cluster (gateway/ = API gateway apps)
│   └── vps25/                    # vps25 apps (runner, buildkit, mittag, dwe)
├── provision/
│   ├── provision-pve-lxc.sh      # LXC provisioning (k3s, optional ArgoCD)
│   ├── default-lxc.conf          # working generic LXC config
│   ├── bootstrap/argocd.sh       # ArgoCD bootstrap for existing clusters
│   ├── bootstrap/k3s-update.sh   # Manual k3s binary update (server/agent)
│   └── pve/k8s-vm/               # VM provisioning (kubeadm + cloud-init)
├── templates/                    # Copy-paste templates: app manifests, namespaces, deploy-branch CI, registry secrets
└── doc/                          # Documentation
```

## Tech Stack

| Layer | LXC Path | VM Path |
|---|---|---|
| **Virtualization** | Proxmox VE LXC (Debian 13) | Proxmox VE VM (Ubuntu 26.04) |
| **Kubernetes** | k3s | kubeadm + containerd |
| **Manifests** | Kustomize (apps) + Helm (add-ons) | Kustomize (apps) + Helm (add-ons) |
| **GitOps** | ArgoCD (Root App) | ArgoCD (Root App, bootstrapped) |
| **Gateway API** | – | NGINX Gateway Fabric (GitOps) |
| **CNI** | k3s built-in (Flannel) | Flannel or Calico (`CNI`) |

> **Kubernetes version:** the VM is pinned to **1.36** because ArgoCD 3.5 is
> tested up to 1.36. The LXC path follows `K3S_VERSION` (empty = latest; set it to pin).
>
> **Proxmox VE:** tested with **PVE 9**. Provisioning works unchanged after the
> 8 → 9 upgrade.

## Apps

| App | Namespace | NodePort | Description |
|---|---|---|---|
| Uptime Kuma | `uptime-kuma` | 30001 | Self-hosted uptime monitoring |
| Ollama Bridge | `ollama-bridge` | 30008 | OpenAI ↔ Ollama API proxy |
| Gitea Runner | `gitea-runner` | – | Gitea Actions runner with native K8s job pods and BuildKit |
| BuildKit | `buildkit` | – | Central image builder for Gitea Actions |
| Mittagstisch | `mittag` | – | UI on its own host (canonical URL); manifests in `YOUR_USER/mittag` (`deploy` branch) |
| YouTube Link Cleaner | `youtube-cleaner` | – | Cleans YouTube tracking links in Discord/Matrix; app-owned `deploy` branch, see [`doc/discord-matrix-link-cleaner.md`](doc/discord-matrix-link-cleaner.md) |
| DWE (docker-watch-exploits) | `dwe` | – | Docker image/app version CVE report; app-owned `deploy` branch, prefix `/cve` |
| NGINX Gateway Fabric | `nginx-gateway` | 30080 (HTTP data plane) | Gateway API implementation |

> App-owned deployments (e.g. Mittagstisch, YouTube Link Cleaner) keep their Kustomize base and
> overlay in the application repository. This repo keeps only the ArgoCD
> Application and the cluster-wide conventions.
>
> Ready-to-copy templates for plain Docker images, app-owned `deploy` branches,
> root-app-owned namespaces/Pod Security and registry pull/push Secrets live in
> [`templates/`](templates/README.md).

## Feature Status

| Status | Feature |
|---|---|
| ✅ | PVE-LXC provisioning (idempotent Bash script) |
| ✅ | PVE-VM provisioning (kubeadm + cloud-init) |
| ✅ | ArgoCD Root App + auto-deploy (k3s and kubeadm VM) |
| ✅ | Gateway API via NGINX Gateway Fabric (GitOps, VM) |
| ✅ | Helm charts for add-ons (ArgoCD, NGINX Gateway Fabric) |
| 🚧 | `vps25` cluster onboarding (externally provisioned k3s, deployment pending) |
| 🚧 | Gitea Actions runner on `vps25` (native job pods, BuildKit remote) |
| 🔲 | Secrets manager (external-secrets / sealed-secrets) |

## Provisioning

Both paths are deliberate trade-offs – the right choice depends on RAM, isolation needs and learning goal:

- **LXC + k3s:** A privileged LXC reduces isolation and k3s needs several LXC-specific tweaks. But k3s is more than just an easier install: it ships a preconfigured Traefik ingress and omits HA components that are unused on a single node anyway. With tight RAM on a single-node host, an LXC with a slimmed-down control plane is often the only practical option. (This repo disables k3s Traefik in the LXC path by default.)
- **VM + kubeadm (vanilla):** Uses more RAM but stays close to upstream Kubernetes and matches the kubeadm/kubectl routine learned for the CKA. On a root server with spare RAM, a full vanilla installation can run alongside an existing Docker stack without migrating that stack immediately.

### LXC (k3s)

Idempotent Bash script that sets up k3s inside a PVE LXC container.

```bash
./provision-pve-lxc.sh <config>           # full run
./provision-pve-lxc.sh <config> --step N  # resume from step N
./provision-pve-lxc.sh <config> --list    # list steps
./provision-pve-lxc.sh <config> --yes     # accept privileged LXC (automation)
```

`ARGOCD_ENABLED=false` skips the ArgoCD steps and provisions plain k3s.

See [`doc/lxc-k3s.md`](doc/lxc-k3s.md) for the full manual guide.

### VM (kubeadm + cloud-init)

Creates a single-node K8s cluster on a Proxmox VM using cloud-init.

```bash
cd provision/pve/k8s-vm
./create-k8s-vm.sh default.conf          # vanilla K8s
./create-k8s-vm.sh default-argocd.conf   # ArgoCD + Gateway API
./create-k8s-vm.sh default-fast.conf     # same, no first-boot apt upgrades
```

See [`provision/pve/k8s-vm/README.md`](provision/pve/k8s-vm/README.md) for details.

## Best Practices

- **Pin versions** – Kubernetes, ArgoCD chart, NGF and Gateway API CRDs are versioned in Git; no `latest` for add-ons.
- **Read-only repo access** – use a per-cluster SSH deploy key, or anonymous HTTPS for a public repo.
- **No secrets in Git** – use sealed-secrets or external-secrets.
- **Choose the distro by constraints, not dogma** – RAM-constrained single node: LXC/k3s is often pragmatic; spare RAM and upstream routine: vanilla kubeadm VM. Document the trade-offs (privileged LXC, disabled Traefik in the LXC path, no HA components needed) instead of calling one path universally better.
- **NetworkPolicy** needs a CNI that enforces it – use `CNI=calico` (`default-calico.conf`); Flannel does not enforce NetworkPolicy.
- **Verify changes** with [`doc/feature-tests.md`](doc/feature-tests.md).

## Security Caveats

> ⚠️ This is a homelab project – not production-ready.

- Privileged LXC containers can compromise the Proxmox host.
- LXC root user has write access to the `.mounted` script executed by PVE host root.
- For critical workloads, use an isolated VM with proper Kubernetes storage services.

## Lessons Learned

- Docker Compose → Kubernetes is relatively easy, but complexity increases.
- Helm templates are needed for complex applications.
- LXC/k3s requires tinkering and reduces isolation, but on a RAM-constrained single node it is often the only practical option; with spare RAM, vanilla kubeadm on a VM is the cleaner path and can coexist with an existing Docker stack.
- k3s is not only a beginner shortcut: a preconfigured ingress (Traefik) and skipping HA components useless on a single node are real advantages – as long as you keep the trade-offs visible.

## License

[MIT](https://opensource.org/license/mit)
