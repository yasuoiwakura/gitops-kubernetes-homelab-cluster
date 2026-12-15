# ArgoCD Install/Update for Existing Clusters

Small, idempotent script for clusters that are **not** provisioned by
`provision-pve-lxc.sh` or `provision/k8s-vm/create-k8s-vm.sh` – for example an
externally provisioned VPS with k3s.

It has **one job**:

```bash
helm upgrade --install <release> argo/argo-cd -f <values.yaml>
```

Then it registers the Git repository and applies the root Application. The
same command installs and updates ArgoCD. There are no install/reuse modes and
no command-line parameter orgies.

ArgoCD settings (service type, `--insecure`, `--rootpath`, ...) live in the
Helm values YAML, not in shell flags.

## Requirements

- `kubectl` with access to the target cluster
- `helm`
- `ssh-keyscan` (for `ssh://` repository URLs)
- a read-only SSH deploy key whose public key is added to the Gitea repository

## Quick Start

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

## Updating ArgoCD

Edit `private/example-argocd-values.yaml` (chart version in the config) and run
the same command again:

```bash
bash provision/bootstrap/argocd.sh --config private/example-argocd.conf
```

The script always runs `helm upgrade --install`; it does not reinstall or
delete PVCs/Secrets. If ArgoCD exists but the Helm release is missing, it
refuses to overwrite it.

## What the script does

1. Checks the Kubernetes context and tools.
2. Verifies that an existing ArgoCD is backed by the configured Helm release.
3. Captures the Git SSH host key.
4. Runs `helm upgrade --install` with the values file.
5. Waits for `argocd-server`, `argocd-repo-server` and the application
   controller.
6. Creates/updates the ArgoCD repository Secret.
7. Applies the root Application.
8. Prints UI access, admin password and sync status.

## Configuration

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

## UI Access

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

## Notes

- The script does not create application Secrets such as runner tokens.
  Create them before or after the sync; affected pods retry until they exist.
- The root Application must use the same `repoURL` as `ARGOCD_REPO_URL`;
  the script warns if it does not.
- If ArgoCD already exists but was not installed with a Helm release named
  `ARGOCD_HELM_RELEASE`, the script stops instead of overwriting it. Patch or
  adopt it first, or set the correct release name.
