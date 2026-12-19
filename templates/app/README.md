# App Manifest Template

Generic Kubernetes manifests for **any container image** – upstream/plain
Docker images as well as images built by the app's own CI. Layout:
`deploy/base` + `deploy/overlays/__CLUSTER__`; can be copied into an app repo
or mapped into `k8s-apps` (`base/<app>` + `overlays/<cluster>/<app>`).

**Copy/rename commands, placeholders and the generated-branch contract are
canonical in [`../README.md`](../README.md).** This file covers only the app
manifests and the image/config mapping.

## Files

| File | Purpose |
|---|---|
| `deploy/base/kustomization.yaml` | Resources + `configMapGenerator` from `.env.gitops` |
| `deploy/base/deployment.yaml` | Singleton-safe Deployment: non-root, read-only rootfs, probes, resources, `/tmp` emptyDir |
| `deploy/base/service.yaml` | ClusterIP Service |
| `deploy/base/.env.gitops` | Non-secret runtime defaults → ConfigMap `__APP__-config` |
| `deploy/base/pvc.yaml.example` | Optional RWO PVC (SQLite/files) |
| `deploy/base/ingress.yaml.example` | Optional host Ingress for the Docker-Traefik edge (`traefik-edge`) |
| `deploy/overlays/__CLUSTER__/kustomization.yaml` | Cluster overlay with the single `images:` entry CI pins |
| `argocd/application-app-owned.yaml` | Application for a CI-generated `deploy` branch |
| `argocd/application-central.yaml` | Application when manifests live in `k8s-apps` |
| `argocd/README.md` | Optional `spec.info`, instance patches, ExternalSecret delete |
| `compose.yml`, `.env.example` | Optional local/dev Compose reference; never applied by ArgoCD |

Namespaces are **not** in this template: the cluster root app owns them in
`k8s-apps/argocd/<cluster>/namespaces/` (template
`../namespaces/namespace.yaml`, wave `-10`). The manifests are
**namespace-neutral** (no `metadata.namespace` in base); the ArgoCD Application
`destination.namespace` assigns the instance namespace, so the same app repo can
be deployed multiple times into different namespaces without competing
Namespace definitions. Do not use `CreateNamespace=true`. The Namespace
template has `Prune=false,Delete=false`, so removing an app leaves its Namespace
and out-of-band Secrets/PVCs for manual cleanup (see
`../namespaces/README.md` and `../README.md`). An explicit app-owned Namespace
exception is documented there as `namespace-app-owned.yaml.example`; it is not
the default and defeats namespace-neutral multi-instance deployments.

## Plain Docker image vs app-owned build

**Plain image:** no CI and no `deploy` branch. Set the real image in
`deploy/overlays/__CLUSTER__/kustomization.yaml` (or `deployment.yaml`) and pin
an immutable tag/digest; use `argocd/application-central.yaml` when the
manifests live in `k8s-apps`.

**App-owned:** copy the matching workflow from `../deploy-branch/`; ArgoCD uses
`argocd/application-app-owned.yaml` (`targetRevision: deploy`). CI pins the
immutable digest in the overlay and replaces the `newTag:` line on the generated
branch. The full contract is in [`../README.md`](../README.md#contract-for-a-generated-deploy-branch).

### Two registry hosts (app-owned private Gitea/BuildKit)

CI pushes to the internal push endpoint configured by the Gitea Actions
variable `REGISTRY_PUSH_HOST` (HTTP); the Kubernetes manifest references the
public pull host `cr.example.com` (vps25). Both are the **same Gitea registry**,
so the manifest digest is identical. The `images[].name` in the overlay is
always the **pull host**, not the push host. `cr.example.com` is stored
redundantly in the templates; the Gitea Actions variable `REGISTRY_PULL_HOST`
is authoritative and may be changed remotely. The workflow does not fall back
to the repo value: it fails if the variable is missing or mismatched.
Concrete generated-overlay example:
[`../deploy-branch/README.md#generated-overlay-both-providers`](../deploy-branch/README.md#generated-overlay-both-providers).
For public GitHub + GHCR there is no second host: CI pushes to `ghcr.io/...` and
the overlay `images[].name` is `ghcr.io/__OWNER__/__REPO__`.

## compose.yml and .env.gitops

`compose.yml` and `.env.example` are optional local/dev aids for plain Docker
images; ArgoCD never applies them. They document the same image/ports/env/volumes
so manifests and local runs stay in sync.

| Compose | Kubernetes template |
|---|---|
| `image:` | `deployment.yaml` `image:` / overlay `images:` (pinned by digest) |
| `ports:` | `containerPort` + `service.yaml` (optional Ingress) |
| `env_file:` non-secret defaults | `deploy/base/.env.gitops` → ConfigMap `__APP__-config` via `envFrom` |
| local `.env` secrets | out-of-band Kubernetes Secret in `__NAMESPACE__` (`../secrets/README.md`) |
| `volumes:` | `pvc.yaml.example` + `volumeMounts`/`volumes`; keep `strategy: Recreate` for RWO/SQLite |
| `healthcheck:` | `startupProbe`/`livenessProbe`/`readinessProbe` |
| `restart:` | Deployment + ArgoCD `syncPolicy.automated` |

Rules for `.env.gitops`:
- Committed, non-secret defaults only (timezone, log level, public URL, ports,
  feature flags). No tokens, passwords or keys.
- Kustomize generates ConfigMap `__APP__-config` with stable name
  (`disableNameSuffixHash: true`). After changing it, restart the Deployment
  (`kubectl -n __NAMESPACE__ rollout restart deploy/__APP__`); env vars are read
  at container start.
- Real per-deployment values go into the ArgoCD Application in `k8s-apps` as
  inline Kustomize patches (`argocd/README.md`), not into app-repo examples.
- `.env.example` documents local compose secrets; copy to `.env` (gitignored)
  and create the real Kubernetes Secret out of band.

## Adapt before use

1. Follow `../README.md` copy recipes and replace all placeholders (including
   renaming `deploy/overlays/__CLUSTER__`). App manifests stay namespace-neutral;
   the root app creates the Namespace in `argocd/<cluster>/namespaces/`.
2. Adapt probes (`/healthz`, `/readyz`), container port and resources. If the
   image has no HTTP health endpoint use `tcpSocket`/`exec` or remove probes.
3. `securityContext` assumes a non-root image with UID/GID `10001` and a
   read-only root filesystem. Many upstream images need adjustments (writable
   `/data`, different runAsUser, root); relax only what the image requires.
4. Private image only: create `gitea-pull` (or `ghcr-pull` for private GHCR) in
   `__NAMESPACE__` and uncomment `imagePullSecrets` + `--docker-server` matching
   the image host exactly (`../secrets/README.md`). Public GHCR needs none.
5. App Secret only: uncomment `secretRef` and create the Secret out of band in
   `__NAMESPACE__`; runbook hints/notes are in `argocd/README.md` and
   `../secrets/README.md`.
6. Ingress is optional: copy `ingress.yaml.example` to `ingress.yaml`, add it to
   `resources:`, replace `__PUBLIC_HOST__`/`__CERT_RESOLVER__`.
   `ingressClassName: traefik-edge` routes to the Docker-Traefik edge (TLS +
   host; preferred canonical route with an own subdomain); class `traefik` is
   k3s Traefik for hostless path routes (e.g. legacy `/app`, needs strip-prefix
   middleware for non-root apps).
7. Pod Security: the default root-owned Namespace uses `enforce: baseline`. If
   the workload needs `hostPath`/privileged (e.g. a Docker-socket proxy), do not
   leave `enforce: baseline` while expecting it to run; read
   `../namespaces/README.md` and choose the explicit exception.

## Pitfalls

- `app.kubernetes.io/*` label keys are **not** placeholders; leave them alone.
  Only replace the `__...__` tokens from `../README.md`.
- Changing `.env.gitops`/a Secret updates the objects in the cluster but not env
  vars in a running pod; restart the Deployment.
- `imagePullSecrets` lives in `__NAMESPACE__`; the Secret's `--docker-server`
  must match the image reference host exactly, or you get `ImagePullBackOff`.
- `example.com/required-secrets` is only a UI hint; `secretRef`/`envFrom` plus
  the existing Secret are authoritative.
- The `Application` credentials/troubleshooting, optional patches and `spec.info`
  runbook snippets are in `argocd/README.md`. Docs like
  `k8s-apps/doc/gitea-runner.md` or `k8s-apps/doc/lessons/LL-008-app-owned-deployments.md`
  exist in the `k8s-apps` repo, not inside copied app repos.
