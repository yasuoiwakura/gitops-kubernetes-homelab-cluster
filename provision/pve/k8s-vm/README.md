# Kubernetes VM Provisioning for Proxmox VE

Creates a single-node Kubernetes cluster on a Proxmox VM using cloud-init.

## Files

| File | Description |
|---|---|
| `create-k8s-vm.sh` | Main script (run on PVE host) |
| `k8s-cloud-init.yaml` | Cloud-init template (kubeadm + Flannel) |
| `default.conf` | Minimal vanilla Kubernetes, Flannel (2 GB) |
| `default-calico.conf` | Vanilla Kubernetes with Calico, NetworkPolicy (3 GB) |
| `default-argocd.conf` | ArgoCD + Gateway API from public GitHub (3 GB) |
| `default-fast.conf` | Same as `default-argocd.conf`, no apt upgrades |
| `debug.conf` | Minimal config (SSH test only) |

## Quick Start

```bash
# Upload files to Proxmox host
scp create-k8s-vm.sh k8s-cloud-init.yaml default*.conf root@proxmox-host:/root/

# SSH and run (minimal vanilla K8s)
ssh root@proxmox-host "chmod +x /root/create-k8s-vm.sh && /root/create-k8s-vm.sh default.conf"

# or Calico for NetworkPolicy testing
ssh root@proxmox-host "/root/create-k8s-vm.sh default-calico.conf"

# or full GitOps (ArgoCD + Gateway API)
ssh root@proxmox-host "/root/create-k8s-vm.sh default-argocd.conf"
```

## Configuration

| Variable | Default | Description |
|---|---|---|
| `VMID` | 9000 | Proxmox VM ID |
| `VM_NAME` | k8s-node | VM hostname |
| `MEMORY` | 2048 (default-argocd.conf: 3072) | RAM in MB |
| `CORES` | 2 | CPU cores |
| `STORAGE` | local-lvm | Proxmox storage |
| `DISK_SIZE` | 20G | Disk size |
| `K8S_VERSION` | 1.36 | Kubernetes version (newest tested with ArgoCD 3.5) |
| `CNI` | flannel | `flannel` or `calico` (Calico enforces NetworkPolicy) |
| `CALICO_VERSION` | v3.33.0 | Calico release used when `CNI=calico` |
| `CIUPGRADE` | 1 | Proxmox cloud-init package upgrade (`0` = off; `default.conf` uses `0`) |
| `PACKAGE_UPGRADE` | `true` | Run apt upgrade in cloud-init (`default-fast.conf`: `false`) |
| `IP_ADDRESS` | 192.168.1.100/24 | Static IP with CIDR |
| `GATEWAY` | 192.168.1.1 | Network gateway |
| `DNS_SERVER` | 8.8.8.8 8.8.4.4 | DNS server(s), space-separated |
| `K8S_CONVENIENCE` | `false` | Install `kubectx`/`kubens`, `k` alias + bash completion |
| `PROVISION_STATUS` | `false` | Show cloud-init stage + duration on login |
| `PROVISION_ROLE` | `k8s-vm` | Label shown in the provisioning status block |
| `ARGOCD_ENABLED` | `false` | Install ArgoCD, connect the repo, apply the root app |
| `ARGOCD_CHART_VERSION` | `10.11.6` | argo-cd Helm chart (ArgoCD 3.5.6) |
| `ARGOCD_NODEPORT` | 30444 | HTTPS NodePort for the ArgoCD UI (HTTP: 30081) |
| `ARGOCD_REPO_URL` | – | Git repo URL |
| `ARGOCD_REPO_KEY` | `/root/.ssh/argocd` | Private deploy key on the PVE host (SSH only; empty for public HTTPS) |
| `ARGOCD_ROOT_APP_PATH` | `argocd/k8s-lain` | Root app path in the repo |
| `ARGOCD_TARGET_REVISION` | `main` | Branch/tag the root app tracks |
| `GATEWAY_ENABLED` | `false` | Include `argocd/k8s-lain/gateway/` (Gateway API CRDs, NGF, Gateway) |

## Snapshots

Snapshots depend on the **storage type and disk format**, not on the cloud
image. The Ubuntu cloud image is only the import source; `qm disk import`
converts it to the target storage's format.

| Storage | Disk format | Snapshots |
|---|---|---|
| `lvmthin`, `zfspool` (ZFS), Ceph RBD | raw | yes, native |
| `dir`, NFS, CIFS | `qcow2` | yes (internal qcow2; the VM pauses while it runs) |
| `dir`, NFS, CIFS | `raw` | **no** – `The current guest configuration does not support taking new snapshots` |
| thick `lvm`, iSCSI/FC (PVE 9) | `qcow2` + `snapshot-as-volume-chain 1` | yes |

On `zfspool`, disk snapshots are metadata-only and near-instant (the same
copy-on-write delta idea as VMware). Including RAM (`--vmstate 1`, or the
**Include RAM** checkbox in the UI) writes the full RAM to storage and pauses
the VM – that is what makes a snapshot take a long time.

Check which layout a VM uses:

```bash
qm config <VMID> | grep -E '^(scsi|virtio|sata|ide|efidisk|tpmstate)'
grep -A5 '<storage-id>' /etc/pve/storage.cfg
pvesm status --storage <storage-id> --format 1
```

If the disk is `raw` on a directory storage (volume ID like
`<storage>:<VMID>/vm-<VMID>-disk-0.raw`), convert it to qcow2 with the VM shut
down:

```bash
qm disk move <VMID> scsi0 <storage-id> --format qcow2 --delete 1
```

Alternatively move the disk to LVM-thin or a real ZFS (`zfspool`) storage,
which supports snapshots natively:

```bash
qm disk move <VMID> scsi0 local-lvm --delete 1
```

For future disks on a directory storage, set the default format once:
`pvesm set <storage-id> --format qcow2`.

> **TPM:** a TPM state disk is storage-format `raw` and currently prevents
> snapshots. An EFI disk must also be on a snapshot-capable storage.

## Public Configs

| Config | Purpose |
|---|---|
| `default.conf` | Minimal vanilla Kubernetes (Flannel), no ArgoCD/gateway, 2 GB RAM |
| `default-calico.conf` | Vanilla Kubernetes with Calico (NetworkPolicy), 3 GB RAM |
| `default-argocd.conf` | ArgoCD + Gateway API from the public GitHub repo (anonymous HTTPS, no deploy key), 3 GB RAM |
| `default-fast.conf` | Same as `default-argocd.conf` without first-boot apt upgrades |

```bash
./create-k8s-vm.sh default.conf
./create-k8s-vm.sh default-argocd.conf
./create-k8s-vm.sh default-fast.conf
```

For a private Git repo over SSH, set `ARGOCD_REPO_URL` and `ARGOCD_REPO_KEY`
instead of using the public HTTPS defaults.

## Provisioning Status

`PROVISION_STATUS=true` installs `provision-status` and shows it on interactive
login (`/etc/profile.d/99-provision-status.sh`):

- step `x/6`: `cloud-init packages`, `base`, `kubeadm`, `flannel`, `helm`, `finalize`
- elapsed time, and `PROVISION_START`/`PROVISION_DONE` with duration after completion
- git metadata (repo, branch, short commit, commit date, dirty) and hashes of
  the used `.sh`/`.conf`/`.yaml`
- per-step benchmark with `provision-status --benchmark`

Data lives in the same directory:

| Path | Content |
|---|---|
| `/var/lib/provisioning/start.env` | immutable, injected by `create-k8s-vm.sh` (`PROVISION_START`, git, hashes) |
| `/var/lib/provisioning/state.env` | copy of `start.env` plus `PROVISION_TS_*`, `PROVISION_DONE*` |

On login, `provision-status --short` prints two lines (status/step/elapsed and
the git source). Full details: `provision-status`. Step benchmark:
`provision-status --benchmark`. Live: `watch -n 5 provision-status --short`.

Git metadata is only available when the script is started from a git checkout on
the PVE host; otherwise it shows `unknown` while the hashes still identify the
exact files.

## ArgoCD Bootstrap

`ARGOCD_ENABLED=true` installs ArgoCD via Helm (pinned chart), exposes the UI on
NodePort 30444 (HTTPS) / 30081 (HTTP), registers the Git repo with a read-only
SSH deploy key (or anonymous HTTPS for a public repo) and applies the root
Application (`argocd/root.k8s-lain.yaml`). ArgoCD then syncs everything under
`argocd/k8s-lain/`.

The chart is installed without `--wait`; afterwards the provisioning waits for
the `argocd-server`, `argocd-repo-server` and `argocd-application-controller`
pods to become Ready. `done` is only written if `argocd-server` and the
application controller are Ready.

Precondition for **SSH** repos: `ARGOCD_REPO_KEY` must be a private key on the
PVE host whose public key is added to the Git server as a read-only deploy key:

```bash
ssh-keygen -t ed25519 -f /root/.ssh/argocd -N "" -C "argocd@k8s-node"
# add /root/.ssh/argocd.pub as a read-only deploy key in your Git server
```

For a **public HTTPS** repo, leave `ARGOCD_REPO_KEY` empty and set
`ARGOCD_REPO_URL=https://...`.

After provisioning:

- UI: `https://<VM_IP>:30444`
- user: `admin`
- password: `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`

## API Gateway (GitOps)

`GATEWAY_ENABLED=true` includes `argocd/k8s-lain/gateway/` in the root app
(otherwise it is excluded via `directory.exclude: gateway/*`). ArgoCD then
installs and manages:

- Gateway API **standard** CRDs, pinned to `v2.8.0`
- **NGINX Gateway Fabric** chart `2.8.0` in namespace `nginx-gateway`
- the `Gateway` resource from `base/gateway/` (`gatewayClassName: nginx`)

The data plane Service is `NodePort`; HTTP (listener 80) is exposed on
**30080**. The apps sync in waves: CRDs/OCI repo secret → NGF → Gateway.

Child applications (including the Gateway) track `main`. Merge the GitOps
changes to `main` before enabling the gateway, or temporarily adjust
`targetRevision` in `argocd/k8s-lain/gateway/gateway.yaml` for testing.

## Calico / NetworkPolicy

Set `CNI=calico` (see `default-calico.conf`) to install Calico via the Tigera
operator instead of Flannel. Calico enforces Kubernetes `NetworkPolicy`;
Flannel does not.

- Calico version: `CALICO_VERSION` (default `v3.33.0`, tested with K8s 1.35–1.37)
- Pod CIDR: the Calico `Installation` uses `POD_NETWORK_CIDR`
- Data plane: VXLAN, `natOutgoing: Enabled`
- Readiness: `calico-node` and `calico-kube-controllers` are waited for; `done`
  additionally requires `calico-node` if `CNI=calico`

Verify:

```bash
kubectl get installation default
kubectl -n calico-system get pods
```

## Kubernetes CLI Convenience

Set `K8S_CONVENIENCE=true` in the config (e.g. `default.conf`) to provision:

- `k` → `kubectl` with bash completion
- `kx` → `kubectx`, `kn` → `kubens` (fast context/namespace switching)
- bash completion for `kubectx`/`kubens` and `helm`

It is appended to `/root/.bashrc`, so it applies to interactive root shells.
The toggle is consolidated under this single config variable; `false` (default)
leaves the VM untouched.

## What Cloud-init Does

1. System config (hostname, locale, /etc/hosts)
2. User setup (SSH keys via `qm set --sshkeys`)
3. Package install (containerd, kubeadm, kubelet, kubectl) + optional apt upgrade (`PACKAGE_UPGRADE`)
4. Kernel config (overlay, br_netfilter modules)
5. Containerd setup (cgroup v2)
6. kubeadm init + CNI (`flannel` or `calico` via `CNI`)
7. Helm install
8. Optional ArgoCD bootstrap (`ARGOCD_ENABLED`)
9. Optional Gateway API/NGF (`GATEWAY_ENABLED`)
10. Optional `k` alias, completion, `kubectx`/`kubens` (`K8S_CONVENIENCE=true`)
11. Optional provisioning status on login (`PROVISION_STATUS=true`)
12. Reboot

## Monitoring

```bash
# Proxmox console
qm terminal <VMID>

# SSH (once IP is assigned)
ssh root@<VM_IP> "cloud-init status"
ssh root@<VM_IP> "tail -f /var/log/cloud-init-output.log"
```

## Verification

```bash
ssh root@<VM_IP>
kubectl get nodes
kubectl get pods -A
```

## Troubleshooting

| Problem | Check |
|---|---|
| cloud-init won't start | Proxmox task logs, storage path |
| K8s init fails | `/var/log/cloud-init-output.log`, `systemctl status containerd` |
| Network issues | `ip addr show`, `ping $GATEWAY`, `nslookup registry.k8s.io` |
| SSH not reachable | IP in Proxmox GUI, firewall |

### Collect Logs

```bash
ssh root@VM_IP "cloud-init collect-logs"
ssh root@VM_IP "cloud-init status --long"
```

### Common Fixes

- Wait 5-15 minutes after VM start (depends on `PACKAGE_UPGRADE` and disk/network speed)
- Check `/var/log/cloud-init-output.log` for errors
- Ensure swap is disabled: `swapon --show`

See [`HANDOFF.md`](HANDOFF.md) for detailed lessons learned and critical pitfalls.

## Customization

- **Worker Nodes:** Remove `kubeadm init`, add `kubeadm join` with token
- **HA Control Plane:** 3+ VMs, external/stacked etcd, load balancer
- **Custom CNI:** Replace Flannel in `runcmd` section
- **Disk Size:** Increase `DISK_SIZE` for production workloads
