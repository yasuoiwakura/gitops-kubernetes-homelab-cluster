# Bootstrap Scripts for Existing Clusters

Small, idempotent scripts for clusters that are **not** provisioned by
`provision-pve-lxc.sh` or `provision/k8s-vm/create-k8s-vm.sh` – for example an
externally provisioned VPS with k3s.

- [`argocd.sh`](argocd.sh) – installs/updates ArgoCD and applies the root Application.
- [`k3s-update.sh`](k3s-update.sh) – manually updates a k3s node by replacing the binary.

## ArgoCD Install/Update

`argocd.sh` has **one job**:

```bash
helm upgrade --install <release> argo/argo-cd -f <values.yaml>
```

Then it registers the Git repository and applies the root Application. The
same command installs and updates ArgoCD. There are no install/reuse modes and
no command-line parameter orgies.

ArgoCD settings (service type, `--insecure`, `--rootpath`, ...) live in the
Helm values YAML, not in shell flags.

### Requirements

- `kubectl` with access to the target cluster
- `helm`
- `ssh-keyscan` (for `ssh://` repository URLs)
- a read-only SSH deploy key whose public key is added to the Gitea repository

### Quick Start

```bash
# 1. Create a per-cluster deploy key (on the target host)
ssh-keygen -t ed25519 -f /root/.ssh/argocd-example -N "" -C "argocd@example"

# 2. Add /root/.ssh/argocd-example.pub as a read-only deploy key in Gitea.

# 3. Copy and edit config + values
cp provision/bootstrap/example-argocd.conf private/example-argocd.conf
cp provision/bootstrap/example-argocd-values.yaml private/example-argocd-values.yaml
$EDITOR private/example-argocd.conf
$EDITOR private/example-argocd-values.yaml

# 4. Install/update
bash provision/bootstrap/argocd.sh --config private/example-argocd.conf
# or positionally:
# bash provision/bootstrap/argocd.sh private/example-argocd.conf
```

`private/` is excluded from the public GitHub export. Keep real hostnames,
URLs and key paths there.

### Updating ArgoCD

Edit `private/example-argocd-values.yaml` (chart version in the config) and run
the same command again:

```bash
bash provision/bootstrap/argocd.sh --config private/example-argocd.conf
```

The script always runs `helm upgrade --install`; it does not reinstall or
delete PVCs/Secrets. If ArgoCD exists but the Helm release is missing, it
refuses to overwrite it.

### What the script does

1. Checks the Kubernetes context and tools.
2. Verifies that an existing ArgoCD is backed by the configured Helm release.
3. Captures the Git SSH host key.
4. Runs `helm upgrade --install` with the values file.
5. Waits for `argocd-server`, `argocd-repo-server` and the application
   controller.
6. Creates/updates the ArgoCD repository Secret.
7. Applies the root Application.
8. Prints UI access, admin password and sync status.

### Configuration

All variables are documented in [`example-argocd.conf`](example-argocd.conf).
The most important ones:

| Variable | Purpose |
|---|---|
| `ARGOCD_VALUES_FILE` | Helm values YAML for ArgoCD (service type, extraArgs, ...) |
| `ARGOCD_HELM_RELEASE` | Helm release name (default: `argocd`) |
| `ARGOCD_REPO_URL` | Git repository URL (must match the root Application) |
| `ARGOCD_REPO_KEY` | SSH private key for `ssh://` URLs |
| `ARGOCD_REPO_USERNAME` / `ARGOCD_REPO_PASSWORD` | HTTPS credentials instead of SSH |
| `ARGOCD_ROOT_APP_FILE` | Root Application YAML |
| `ARGOCD_ROOT_APP_NAME` | Root Application name (for status checks) |

The Helm values file is the KISS YAML for the complex part. Example:

```yaml
server:
  service:
    type: ClusterIP
  extraArgs:
    - --insecure
    - --rootpath=/argocd
```

### UI Access

`ClusterIP` is the default; use port-forward:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
# open https://localhost:8080
```

Initial admin password:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d
```

Do not expose the ArgoCD UI directly on a public NodePort without an
additional auth layer.

### Notes

- The script does not create application Secrets such as runner tokens.
  Create them before or after the sync; affected pods retry until they exist.
- The root Application must use the same `repoURL` as `ARGOCD_REPO_URL`;
  the script warns if it does not.
- If ArgoCD already exists but was not installed with a Helm release named
  `ARGOCD_HELM_RELEASE`, the script stops instead of overwriting it. Patch or
  adopt it first, or set the correct release name.

## k3s Update (Manual Binary Upgrade)

`k3s-update.sh` implements the manual binary upgrade path from the
[k3s docs](https://docs.k3s.io/upgrades/manual#upgrade-k3s-using-the-binary).
It replaces the k3s binary instead of re-running the install script, so the
existing systemd unit, environment file and config (`/etc/rancher/k3s/config.yaml*`)
stay untouched. The original install arguments are **not** needed.

It is generic for single k3s nodes: it detects the `k3s` (server) or
`k3s-agent` systemd service and the CPU architecture.

### What it does

1. Resolves the target release from the `stable` channel by default (or
   `--channel`/`--version`); refuses downgrades and skipping Kubernetes minor
   versions.
2. Downloads `k3s` (or the matching arch asset) and `sha256sum-<arch>.txt` from
   the official GitHub release and verifies the SHA-256 checksum.
3. Backs up the current binary to
   `/var/backups/k3s/k3s-<old-version>-<YYYYMMDDTHHMMSSZ>` and verifies the
   backup checksum.
4. Atomically replaces `/usr/local/bin/k3s`, restarts the service and waits for
   readiness (server: `/readyz` via `k3s kubectl`; agent: service active).
5. Automatically restores the backup and restarts the old binary if the restart
   or readiness check fails.

### Usage

Run as root on the target node:

```bash
# preview (resolves version, no download/changes)
sudo bash provision/bootstrap/k3s-update.sh --dry-run

# update to the latest stable release
sudo bash provision/bootstrap/k3s-update.sh

# pin a specific release
sudo bash provision/bootstrap/k3s-update.sh --version v1.36.8+k3s1

# stay on / move to a specific minor channel
sudo bash provision/bootstrap/k3s-update.sh --channel v1.36
```

Options:

| Option | Purpose |
|---|---|
| `--version VERSION` | Exact k3s release tag (e.g. `v1.36.8+k3s1`) |
| `--channel CHANNEL` | Channel to resolve (`stable` default, `latest`, `v1.36`, ...) |
| `--dry-run` | Show target URLs/plan without downloading or changing anything |

Environment overrides: `K3S_BIN` (binary path), `K3S_BACKUP_DIR` (default
`/var/backups/k3s`), `K3S_WAIT_TIMEOUT` (seconds, default `180`).

### Version skew and rollback

- **No minor-version skipping:** `v1.36.x -> v1.37.x` is allowed, `v1.36.x ->
  v1.38.x` is refused. If the node is several minors behind, run the script once
  per minor (e.g. `--channel v1.37`, then `stable`).
- **Automatic rollback** happens only if the new binary fails to restart or
  become ready. Backups are kept in `/var/backups/k3s/`.
- **Manual rollback** later:

```bash
ls -1t /var/backups/k3s/
systemctl stop k3s            # or k3s-agent
cp -p /var/backups/k3s/<backup-file> /usr/local/bin/k3s
systemctl start k3s           # or k3s-agent
```

The restart causes a brief API server outage; pods/containers keep running.
Drain/cordon the node first if the workload is sensitive to that, as noted in
the k3s manual upgrade docs. Requirements: Linux with systemd, `curl`,
`sha256sum` (standard on Debian/Ubuntu).
