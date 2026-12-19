# provision/ – Cluster Provisioning

> Automated setup for k3s (LXC) and kubeadm (VM) clusters on Proxmox VE.

## Directory Structure

```
provision/
├── provision-pve-lxc.sh    # LXC provisioning (k3s + optional ArgoCD)
├── migrate-docker-volume.sh # Docker volume/bind-mount → Kubernetes PVC
├── default-lxc.conf        # Working generic LXC config
├── example.conf            # Template with all options
├── bootstrap/
│   ├── argocd.sh                 # ArgoCD install/update for existing clusters
│   ├── k3s-update.sh             # Manual k3s binary update (server/agent)
│   ├── example-argocd.conf       # Generic script config
│   ├── example-argocd-values.yaml # Generic ArgoCD Helm values
│   └── README.md
└── pve/
    └── k8s-vm/            # VM provisioning (kubeadm + cloud-init)
```

## Option 1: LXC (k3s)

Idempotent Bash script – steps 0–13, corresponding to [`doc/lxc-k3s.md`](../doc/lxc-k3s.md).

```bash
./provision-pve-lxc.sh <config>           # full run
./provision-pve-lxc.sh <config> --step N  # resume from step N
./provision-pve-lxc.sh <config> --list    # list steps
./provision-pve-lxc.sh <config> --yes     # accept privileged LXC (automation)
```

`UNPRIVILEGED=0` triggers a `Continue? [y/N]` prompt. Use `--yes` or
`I_DONT_CARE_PRIVILEGED_CONTAINERS_ARE_INSECURE=true` for non-interactive runs.

`ARGOCD_ENABLED=false` skips the ArgoCD steps (7, 8, 10–13); a plain k3s
cluster is provisioned. `true` requires `GITEA_REPO_URL`.

**Configs:**
| Config | Description |
|---|---|
| `default-lxc.conf` | Working generic k3s LXC (no ArgoCD) |
| `example.conf` | Template with documented options |

## Option 2: VM (kubeadm + cloud-init)

Creates a single-node K8s cluster on a Proxmox VM.

```bash
cd pve/k8s-vm
./create-k8s-vm.sh default.conf          # vanilla K8s (Flannel), no ArgoCD
./create-k8s-vm.sh default-calico.conf   # vanilla K8s with Calico (NetworkPolicy)
./create-k8s-vm.sh default-argocd.conf   # ArgoCD + Gateway API (public GitHub)
./create-k8s-vm.sh default-fast.conf     # same, no first-boot apt upgrades
./create-k8s-vm.sh debug.conf            # minimal (SSH test only)
```

See [`pve/k8s-vm/README.md`](pve/k8s-vm/README.md) for full documentation.

**Configs:**
| Config | Purpose |
|---|---|
| `default.conf` | Minimal vanilla Kubernetes (Flannel), 2 GB RAM |
| `default-calico.conf` | Vanilla Kubernetes with Calico (NetworkPolicy), 3 GB RAM |
| `default-argocd.conf` | ArgoCD + Gateway API from the public GitHub repo, 3 GB RAM |
| `default-fast.conf` | `default-argocd.conf` without first-boot apt upgrades |
| `debug.conf` | Cloud-init testing (no K8s) |

## Option 3: ArgoCD bootstrap for existing clusters

For clusters that already exist and are not provisioned by the scripts above
(for example an externally provisioned VPS with k3s), use the small
idempotent bootstrap:

```bash
bash provision/bootstrap/argocd.sh --config private/<cluster>-argocd.conf
```

It always runs `helm upgrade --install` with a values file, registers the Git
repository and applies the root Application. The same command installs and
updates ArgoCD. If ArgoCD exists without the matching Helm release, the script
stops instead of overwriting it. See
[`bootstrap/README.md`](bootstrap/README.md).

## Option 4: k3s binary update for existing clusters

For an existing k3s node (server or agent) where the original install arguments
are not available, update by replacing the binary instead of re-running the
install script. Config files, environment file and systemd unit stay untouched:

```bash
# preview
sudo bash provision/bootstrap/k3s-update.sh --dry-run
# update to latest stable (one Kubernetes minor at a time)
sudo bash provision/bootstrap/k3s-update.sh
```

The script verifies the release checksum, keeps a timestamped backup in
`/var/backups/k3s/`, restarts the service, checks readiness and rolls back
automatically on failure. See [`bootstrap/README.md`](bootstrap/README.md) for
options and manual rollback.

## Data migration: Docker volume → Kubernetes PVC

For single-node setups where Docker and k3s share the host, use the migration
script to copy a bind-mount/volume directory into a PVC with checksum
verification. For k3s local-path PVCs it copies directly on the host; the
helper pod is only a fallback for other PV types. First inspect both sides and
get matching suggestions:

```bash
./provision/migrate-docker-volume.sh --discover -n mittag
# or: --discover -n mittag -c /docker/mittag/compose.yml
```

It lists Docker compose mounts and Kubernetes PVC/hostPath mounts with file
counts and sizes, and suggests pairs with the same container mount path.
Without `-c/--compose` it tries `/docker/<namespace>/compose.yml` first.
Run without arguments or with `--help` for the full option list and examples.
Then run the migration:

```bash
./provision/migrate-docker-volume.sh \
  --name mittag --namespace mittag --pvc mittag-data \
  --source /docker/mittag/untracked/data \
  --container mittag-mittagstisch-1 \
  --deployment mittag \
  --argocd-app mittag --argocd-root root-vps25 \
  --replace
```

It pauses Argo CD auto-sync, stops the source container, creates a tar.gz
backup, scales the target Deployment to 0, copies directly into the local PV
`hostPath` (or via a short-lived helper pod for non-local PVs), compares
SHA-256 checksums, then restores the Deployment and Argo CD. Databases such as
MariaDB/PostgreSQL need logical dumps instead of a raw directory copy. Run the
script with `--help` for all options and warnings.

## LXC vs VM

| | LXC (k3s) | VM (kubeadm) |
|---|---|---|
| **K8s Distribution** | k3s (lightweight) | kubeadm (upstream) |
| **OS** | Debian 13 | Ubuntu 26.04 |
| **Setup** | Bash script (steps 0–13) | cloud-init (automated) |
| **Use Case** | Quick, resource-efficient | Full K8s, production-grade |
