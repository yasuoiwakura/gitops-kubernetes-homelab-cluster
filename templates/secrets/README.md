# Registry and Application Secrets

How the `vps25` app pattern uses registry pull/push credentials, application
Secrets and ArgoCD repository credentials. No secret values belong in Git.
Replace placeholders from [`../README.md`](../README.md).

## Overview

| Credential | Where it lives | Scope / permissions | Managed by |
|---|---|---|---|
| Registry **pull** Secret (`gitea-pull`) | Kubernetes Secret, type `kubernetes.io/dockerconfigjson`, in **each app namespace** | Gitea PAT `read:package` (user-wide); `--docker-server` must match the image host exactly | created out of band (kubectl / script / future ESO/Sealed Secrets) |
| Registry **push** config | Gitea Actions variable `REGISTRY_PUSH_HOST` (internal push endpoint) + secret `REGISTRY_TOKEN` (not Kubernetes), or GitHub `GITHUB_TOKEN` with `packages: write` | Gitea PAT `write:package`; never the pull token | Gitea Actions variables/secrets (repo override of user/org variable); GitHub Actions token |
| App secrets (API tokens, DB passwords) | Kubernetes Secret in the app namespace (`__NAMESPACE__`); referenced via `envFrom.secretRef` / `secretKeyRef` / volumes | per app, created out of band (or future ESO/Sealed Secrets/SOPS) | out of band; rotation/backup manual today |
| ArgoCD **repo** credentials | Secret in namespace `argocd` (`repo-creds` with URL prefix, or per-repo `repository`) | read-only access to app repos for the dedicated machine user | ArgoCD bootstrap/operator, one SSH key |

## Registry pull Secret (`gitea-pull`)

Only for **private** images (Gitea registry). Public packages (for example a
public GHCR package) need **no** pull Secret; do not create one "just in case".

Create a user-wide Gitea PAT with scope `read:package` (separate from the CI
push token; ideally one read-only PAT per cluster for separate revocation),
then create a `docker-registry` Secret in the app namespace:

```bash
kubectl -n __NAMESPACE__ create secret docker-registry gitea-pull \
  --docker-server=cr.example.com \
  --docker-username=<gitea-user> \
  --docker-password='<READ_PACKAGE_PAT>' \
  --dry-run=client -o yaml | kubectl apply -f -
```

Reference it on the Pod (or on the ServiceAccount) in the **same** namespace:

```yaml
spec:
  template:
    spec:
      imagePullSecrets:
        - name: gitea-pull
```

Rules:
- `--docker-server` must be exactly the host part of the image reference,
  including a non-default port (`cr.example.com` for
  `cr.example.com/__OWNER__/__REPO__`). A mismatch gives
  `ImagePullBackOff`.
- The Gitea registry may be reachable via a public TLS hostname
  (`cr.example.com`) and an internal plain-HTTP push endpoint
  (Gitea Actions variable `REGISTRY_PUSH_HOST`). Both point to the same
  registry and the same manifest digest, but a Kubernetes manifest must use the
  pull hostname consistently, and the pull Secret's `--docker-server` must match
  it. Do not use the push endpoint in the Kubernetes image reference/Secret
  unless you really pull via that host.
- `imagePullSecrets` is consumed by the **kubelet**; the Secret is not mounted
  into the container. It still is a normal namespaced Secret object, readable
  by anyone with `get secrets` RBAC in that namespace (the default
  ServiceAccount usually has none).
- Never commit the generated YAML or the PAT. If the Secret is later managed
  declaratively, use ESO or Sealed Secrets/SOPS instead.

## Registry push Secret (CI)

The push token is not a Kubernetes Secret; the CI job reads it from its own
secret store:

- **Gitea Actions (private apps):** Actions variable `REGISTRY_PUSH_HOST` =
  internal plain-HTTP push endpoint `host:port` (user/org variable as default,
  repository variable with the same name overrides it) and Secret
  `REGISTRY_TOKEN` = Gitea PAT with scope `write:package`. The workflow reads
  `${{ vars.REGISTRY_PUSH_HOST }}` and `${{ secrets.REGISTRY_TOKEN }}`; a
  preflight step fails early with a specific error naming the missing
  variable/secret. The workflow writes `~/.docker/config.json` itself instead
  of calling `docker login` (which tries HTTPS); the remote BuildKit daemon
  pushes the image itself (`docker/build-push-action` with `push: true`, no
  `load: true` + separate push). BuildKit needs
  `[registry."<push-host>"] http = true, insecure = true` in its
  `buildkitd.toml`. The job pod does not need the token after the push; the
  deploy job must not receive it at all.
- **GitHub Actions (public apps):** `GITHUB_TOKEN` with `packages: write`
  pushes to `ghcr.io/<owner>/<repo>`; the deploy job only gets
  `contents: write`. No extra registry Secret is needed.
- Separate build and deploy jobs: build = `contents: read` + push token;
  deploy = `contents: write` + no registry token. Never reuse the CI push token
  for pulls.
- If the Gitea Actions token cannot push the deploy branch (`403`), enable
  `contents: write` for Actions in the repository settings or use a PAT-backed
  Secret as documented in the operating notes (`k8s-apps` repo).

### Private GHCR packages

If a GitHub app's package is private instead of public, create a pull Secret in
the app namespace with a PAT that has `read:packages`:

```bash
kubectl -n __NAMESPACE__ create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io \
  --docker-username=<github-user> \
  --docker-password='<READ_PACKAGES_PAT>' \
  --dry-run=client -o yaml | kubectl apply -f -
```

Reference `ghcr-pull` in `imagePullSecrets`.

## Can resources share one Secret across namespaces?

**Not for Pod references.** Kubernetes Secrets are namespace-scoped:
`env[].valueFrom.secretKeyRef`, `volumes[].secret.secretName` and
`spec.imagePullSecrets` have no namespace field and always resolve in the Pod's
namespace. There is deliberately no built-in cross-namespace reference.

RBAC is not a clean workaround:
- A `Role`/`RoleBinding` in namespace B can let a ServiceAccount from namespace
  A read Secrets in B via the API.
- That does **not** help `imagePullSecrets`, because the **kubelet** fetches
  the referenced Secret from the Pod's own namespace; it does not use the Pod's
  ServiceAccount RBAC.
- For env/volume secrets, a Pod would have to mount a ServiceAccount token,
  call the API, read the foreign Secret and inject it itself. That weakens the
  namespace/RBAC boundary exactly where it matters and is not recommended.

The practical options are automation or moving the credential out of
namespace-scoped Pod references:

| Pattern | Copies per namespace | Notes / trade-off |
|---|---|---|
| Manual/scripted `gitea-pull` per namespace (default) | N | Explicit, preserves isolation; a small idempotent script/bootstrap can create it in every app namespace. Current setup; no extra controller. |
| **Node-level registry auth** (containerd/k3s `registries.yaml`) | **0** | Simplest on single-node `vps25`: the token lives in the node config, every Pod on the node can pull images with it, no `imagePullSecrets` in manifests. Not managed by ArgoCD; rotation requires updating the node config and restarting k3s/containerd. |
| Reflector / kubernetes-replicator | 1 source, N auto-generated copies | One source Secret with annotations, a cluster-wide controller copies it to allowed namespaces. Solves the copy chore; controller becomes part of the trust boundary; copies still exist physically. |
| Kyverno policy | N auto-generated copies | Policy engine generates/clones the pull Secret per namespace; extra component to operate. |
| External Secrets Operator (ESO) | N materialized Secrets | One external source of truth (e.g. Vault/OpenBao, cloud secret manager), synced into each namespace. Not installed on `vps25` today. |
| Sealed Secrets / SOPS | N encrypted manifests in Git | Encrypted material can live in Git; controller/plugin decrypts per namespace; still one Secret object per namespace. |
| CSI Secret Store | 0 Kubernetes Secrets | Mounts directly from an external provider; more moving parts and provider dependency. |
| ServiceAccount `imagePullSecrets` | N | Only avoids repeating `imagePullSecrets` in every Pod; does not avoid the per-namespace Secret. |

Node-level example (k3s, on the node – not in Git; replace placeholders):

```yaml
# /etc/rancher/k3s/registries.yaml
configs:
  "cr.example.com":
    auth:
      username: <gitea-user>
      password: <READ_PACKAGE_PAT>
```

Apply on every node that runs Pods and restart k3s/containerd afterwards.
Trade-off: any Pod scheduled there can pull any image the token allows; the
token is not exposed to containers. For a single-node homelab this is often
the cleanest way to get rid of per-namespace pull Secrets.

For this repository's clusters: keep per-namespace `gitea-pull` unless the
copy becomes painful; on single-node `vps25` node-level auth is the natural
zero-copy alternative; ESO/Sealed Secrets become relevant once app secrets
should be managed declaratively instead of via `kubectl`.

## Application secrets

- Create app Secrets out of band in the app namespace, e.g.:

  ```bash
  kubectl -n __NAMESPACE__ create secret generic __APP__-secrets \
    --from-literal=APP_API_TOKEN='<token>' \
    --dry-run=client -o yaml | kubectl apply -n __NAMESPACE__ -f -
  ```

- Reference them namespace-locally via `envFrom.secretRef` / `secretKeyRef` /
  `volumes.secret`.
- Pod annotation `example.com/required-secrets: "__APP__-secrets"` and the
  ArgoCD Application `spec.info` entries are UI hints only; neither creates nor
  enforces anything. The `metadata.annotations` block is not a good runbook UI
  for ArgoCD (rendered as one blob with tracking annotations).
- Changing a Secret or ConfigMap does not update env vars in running Pods;
  restart the Deployment
  (`kubectl -n __NAMESPACE__ rollout restart deploy/__APP__`).
- Namespace ownership and cleanup: the cluster root app owns the Namespace
  (`argocd/<cluster>/namespaces/`, see [`../namespaces/README.md`](../namespaces/README.md)).
  The Namespace template has `argocd.argoproj.io/sync-options: Prune=false,Delete=false`:
  removing an Application (or removing the Namespace manifest from Git) leaves
  the Namespace and its out-of-band Secrets/PVCs intact, so cleanup is manual.
  Review/rotate/remove stale Secrets and delete the Namespace explicitly when
  it is no longer needed. Bootstrap/setup scripts should only check or wait for
  the root-owned Namespace, not create/modify/delete it, and create Secrets
  after the Namespace exists.
- No ESO on `vps25`: if an app repo ships an `ExternalSecret`, remove it with a
  Kustomize `$patch: delete` in the ArgoCD Application and create the plain
  Secret out of band (snippet in `../app/argocd/README.md`).
- Kubernetes Secrets are base64-encoded namespaced API objects, not a full
  secret manager (no built-in rotation/versioning/leases by default; etcd
  encryption at rest is optional). Keep rotation and backup of confirmed
  Secrets on the checklist.

## ArgoCD repository credentials (central, not per app namespace)

- ArgoCD repo credentials live once in namespace `argocd`; an Application in an
  app namespace only references the repo URL.
- **`repository` Secret:** exact repo URL, e.g. one read-only deploy key per
  repo.
- **`repo-creds` Secret:** URL prefix; applies to all repos whose URL starts
  with that prefix. A `repository` Secret for an exact URL takes precedence.
- Current operation uses one dedicated Gitea machine user with read access to
  the required repos and one SSH key registered as a `repo-creds` Secret with
  the owner/path prefix:

  ```bash
  kubectl -n argocd create secret generic repo-creds-gitea \
    --from-literal=type=git \
    --from-literal=url=ssh://git@__GIT_HOST__:222/__OWNER__ \
    --from-file=sshPrivateKey=<path-to-key> \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n argocd label secret repo-creds-gitea \
    argocd.argoproj.io/secret-type=repo-creds --overwrite
  kubectl -n argocd rollout restart deploy/argocd-repo-server
  ```

- Error `revision deploy must be resolved` together with
  `SSH_AUTH_SOCK not-specified` almost always means ArgoCD found no matching
  repo credential and fell back to the unavailable SSH agent. Check: branch
  exists, Secret has the right label/key, URL prefix matches the Application
  `repoURL`, machine user has read access, and restart the repo-server (then
  hard refresh).
- Trade-off: a machine-user key covers multiple repos (convenient) but has a
  wider blast radius than a read-only deploy key per repo; keep the user
  scoped to required repos, or use a user per cluster/environment.
