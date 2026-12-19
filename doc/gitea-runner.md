# Gitea Actions Runner on Kubernetes

This directory contains the Kubernetes side of the Gitea Actions runner. It
uses the **native Kubernetes backend** of Gitea Runner 5.x: every job runs in
its own pod. Image builds use a central **BuildKit** daemon via the buildx
remote driver. The job pods do not run a Docker daemon and are not privileged.

> **Scope:** This repository manages Kubernetes workloads only. Gitea itself
> (Docker Compose, registry storage, reverse proxy/Authentik, disk limits) is
> documented outside this public repo.

## Architecture

```text
Gitea (HTTP API + Git)  <--- outbound ---  Gitea Runner (StatefulSet)
                                                |
                                                +-- job pod (ubuntu-latest)
                                                |      |
                                                |      +-- buildx remote
                                                |             |
                                                |             v
                                                |      BuildKit (buildkit ns)
                                                |             |
                                                |             v
                                                |          Registry
                                                +-- job pod ...
```

The runner only connects **outbound** to Gitea. Gitea does not call the
runner. Therefore the runner does not need an Ingress, a TLS certificate, or
a public Service.

For a runner on the same host as Gitea in a **single-node** cluster, point
`GITEA_INSTANCE_URL` directly at the Docker bridge gateway, for example
`http://172.17.0.1:3000`. Gitea must publish its HTTP port on that address.
The public reverse proxy and its forward-auth middleware are bypassed.

For a multi-node cluster or a runner in another network, use a stable
Service/proxy, a VPN/internal hostname, or a dedicated CI hostname without
forward auth. The bare Docker bridge IP is node-local in that case.

## Components

| File | Purpose |
|---|---|
| `namespace.yaml` | `gitea-runner` namespace with baseline Pod Security |
| `serviceaccount.yaml` | Identity used by the runner to create job pods |
| `rbac.yaml` | Namespaced permissions for pods, exec, logs and secrets |
| `configmap-env.yaml` | `GITEA_INSTANCE_URL` (overlay-specific) |
| `configmap-config.yaml` | Runner configuration, BuildKit host, job pod template |
| `service.yaml` | Headless Service for the StatefulSet |
| `statefulset.yaml` | Gitea Runner 5.x with a 1 GiB registration volume |
| `overlays/vps25/` | Direct Gitea endpoint and cluster patches |
| `argocd/root.vps25.yaml` | App-of-apps root for the target cluster |
| `argocd/vps25/gitea-runner.yaml` | Runner Application |
| `argocd/vps25/buildkit.yaml` | BuildKit Application |
| `base/buildkit/` | BuildKit Deployment, Service, PVC, config, NetworkPolicy |
| `overlays/vps25/buildkit/` | Insecure Gitea registry config |

## Prerequisites

- Kubernetes **1.30+** for the native job pod backend.
- A Gitea instance with Actions enabled and a registration token.
- A storage class for the 1 GiB runner PVC and the 50 GiB BuildKit cache PVC.
- ArgoCD (or another way to apply the manifests).

Create the registration token Secret out of band. It is intentionally not in
Git:

```bash
kubectl -n gitea-runner create secret generic gitea-runner-token \
  --from-literal=token='<registration-token>'
```

Register the runner at the organization or user scope, not instance-wide,
unless you really need all repositories.

Then apply the root Application once (after ArgoCD exists):

```bash
kubectl apply -f argocd/root.vps25.yaml
```

The root app syncs `argocd/vps25/`, which contains the runner and BuildKit
Applications.

## Runner labels

The runner declares one label:

| Label | Job environment |
|---|---|
| `ubuntu-latest` | Pod using `docker.gitea.com/runner-images:ubuntu-latest` |

The native Kubernetes backend does **not** support Docker actions
(`runs.using: docker`) or `docker://` steps. It does support Node actions such
as `docker/setup-buildx-action` and `docker/build-push-action`; those talk to
the remote BuildKit daemon.

## BuildKit

BuildKit is a single, central daemon in its own `buildkit` namespace. It is the
only privileged component; job pods stay unprivileged.

- Image: `moby/buildkit` (pinned)
- gRPC: `buildkitd.buildkit.svc.cluster.local:1234`
- Persistent cache: 50 GiB PVC
- Config: OCI worker, host network mode, GC limits
- Registry config for the plain-HTTP Gitea registry

The runner passes `BUILDKIT_HOST` to every job. The workflow uses:

```yaml
- uses: docker/setup-buildx-action@v4
  with:
    driver: remote
    endpoint: ${{ env.BUILDKIT_HOST }}

- uses: docker/login-action@v3
  with:
    registry: <registry>
    username: <user>
    password: ${{ secrets.REGISTRY_TOKEN }}

- uses: docker/build-push-action@v6
  with:
    context: .
    push: true
    tags: <image>:<tag>
```

For an HTTP registry, use `[registry."host:port"] http = true,
insecure = true` in `buildkitd.toml`; `docker login` may still try HTTPS, so a
manually written Docker config can be used instead.

## Resource and storage model

- Runner pod: 100m/128Mi request, 500m/512Mi limit, 5 GiB ephemeral storage.
- Job pod: 250m/1Gi request, 3 CPU/3Gi limit, 20 GiB ephemeral storage.
- BuildKit: 500m/1Gi request, 4 CPU/8Gi limit; 50 GiB cache PVC.
- Only `/data/.runner` and the BuildKit cache are persistent.
- `runner.capacity: 1` keeps jobs serialized. Increase it only after checking
  CPU, memory and disk headroom.
- `runner.shutdown_timeout` (2h50m) stays below
  `terminationGracePeriodSeconds` (3h) so a rolling update can finish a job.

## Registry imagePullSecret

The runner does not need this for itself. Application Deployments that pull
images from the Gitea registry do.

Create a **user-wide Gitea PAT**:

1. Gitea avatar → **Settings** → **Applications** → **Manage Access Tokens**
2. **Generate New Token**
3. Scope: **`read:package`**
4. Copy the token once.

Then create a Kubernetes pull Secret in every namespace that pulls images:

```bash
kubectl -n <namespace> create secret docker-registry gitea-pull \
  --docker-server=<registry-host> \
  --docker-username=<gitea-user> \
  --docker-password='<PAT>'
```

For the internal vps25 endpoint use `--docker-server=172.17.0.1:3000`;
for the public endpoint use `--docker-server=cr.example.com`. The host must
match the image reference exactly.

Reference it in the application Deployment:

```yaml
spec:
  template:
    spec:
      # Required: Gitea registry pull secret, created once per namespace.
      # Gitea: Avatar -> Settings -> Applications -> Manage Access Tokens
      # Scope: read:package
      # kubectl -n <namespace> create secret docker-registry gitea-pull ...
      imagePullSecrets:
        - name: gitea-pull
```

A user-wide PAT can read all packages the user can access. The Kubernetes
Secret is still namespace-scoped. For separate revocation, use one read-only
token per cluster. Never reuse the CI push token for pulls.

Do **not** put secret values in labels or annotations. Labels are for
identity/selection; annotations are for metadata. A hint like
`example.com/required-secrets: "gitea-pull"` is okay but not enforced.
There is no Kubernetes standard for “required secrets”; the authoritative
place is `imagePullSecrets` plus the secret itself.

## App-owned deployments

An application can keep its Kustomize base and overlays in its own repository
instead of this GitOps repo. The application's CI then publishes a generated
`deploy` branch:

1. Build and push the image.
2. Pin the immutable image digest in the overlay.
3. Force-push the `deploy` branch.

ArgoCD tracks the app repository and that branch. The GitOps repo keeps only
the ArgoCD Application plus cluster-wide conventions.

Ready-to-copy templates for the manifests, both deploy-branch workflows
(GitHub/GHCR and Gitea/BuildKit/registry) and registry pull/push secrets live
in [`templates/`](../templates/README.md).

Requirements:

- ArgoCD needs read access to the app repository: either a read-only deploy
  key or a dedicated machine user whose SSH key is registered once as an
  ArgoCD `repo-creds` secret.
- Do not protect or hand-edit the generated `deploy` branch.
- The synced overlay must use an immutable digest, never a mutable tag.

This keeps the image build and the environment definition in the application
repository while ArgoCD remains the only component that writes to the cluster.

## Limitations

- Docker actions and `docker://` steps are unsupported by the native
  Kubernetes backend.
- BuildKit's gRPC port has no authentication. Isolate it with NetworkPolicy;
  k3s Flannel does **not** enforce NetworkPolicy. For real isolation use
  Calico/Cilium, BuildKit mTLS, or a dedicated build node/VM.
- The privileged BuildKit daemon is the trust boundary. Do not run untrusted
  workloads in the `buildkit` namespace.
- `load: true` and a separate `docker push` do not work with remote BuildKit;
  BuildKit pushes the image itself.
- The Gitea registry is not configured here. Use a dedicated registry hostname
  without forward auth, or a separate registry such as Zot.

## Related private notes

Concrete hostnames, addresses, ArgoCD URLs, disk limits and the Gitea Docker
side are kept in `private/` and excluded from the public export.
