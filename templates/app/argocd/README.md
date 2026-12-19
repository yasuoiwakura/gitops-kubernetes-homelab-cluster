# ArgoCD Application Templates

Two lean variants; both assume the Namespace is owned by the cluster root app
in `k8s-apps/argocd/<cluster>/namespaces/` (template
[`../../namespaces/namespace.yaml`](../../namespaces/namespace.yaml)). The app
manifests are namespace-neutral, so `destination.namespace` assigns the
instance namespace and the same app repo can be deployed into multiple
namespaces:

| File | Use when | Source |
|---|---|---|
| `application-app-owned.yaml` | App repo's CI publishes the generated `deploy` branch | app repo, `targetRevision: deploy`, path `deploy/overlays/__CLUSTER__` |
| `application-central.yaml` | Manifests live in `k8s-apps` (plain image or non-app-owned) | `k8s-apps`, `targetRevision: main`, path `overlays/__CLUSTER__/__APP__` |

Copy the chosen file to `argocd/<cluster>/<app>.yaml`, replace placeholders and
keep the core spec lean. Optional pieces below are **not** in the YAML files to
avoid overloading the templates.

## Application labels (ArgoCD UI filters)

ArgoCD has no separate tag system: UI filters, CLI selectors and API selectors
use `metadata.labels` on the `Application`. Set four orthogonal labels on every
Application (replace `homelab.example.com` with your own DNS prefix; this repo
uses `homelab.example.com/...`):

```yaml
  labels:
    app.kubernetes.io/name: __APP__
    app.kubernetes.io/part-of: __CLUSTER__
    homelab.example.com/exposure: __EXPOSURE__    # public | internal | cluster-only
    homelab.example.com/interface: __INTERFACE__  # web | api | worker | datastore | config
    homelab.example.com/state: __STATE__          # stateful | stateless
    homelab.example.com/category: __CATEGORY__    # infra | dev | admin | personal
```

| Key | Values | Meaning |
|---|---|---|
| `exposure` | `public` | reachable from outside (even behind Authentik/auth) |
| | `internal` | LAN/NodePort/internal route only |
| | `cluster-only` | no Service/Ingress; only in-cluster access or outbound |
| `interface` | `web` | browser UI |
| | `api` | HTTP/API endpoint or network data plane |
| | `worker` | headless daemon/bot/runner/controller/builder |
| | `datastore` | database/storage service |
| | `config` | manifests/CRDs/App-of-Apps without own workload/UI |
| `state` | `stateful` | owns persistent data/storage (PVC/DB/hostPath) |
| | `stateless` | no persistent data (even if the controller is a StatefulSet) |
| `category` | `infra` | platform, network, gateway, storage, monitoring |
| | `dev` | development, CI/CD, build, registry, security tooling |
| | `admin` | operator/admin tools with UI (e.g. ArgoCD, service dashboard) |
| | `personal` | private/non-IT projects and everyday helpers (e.g. Mittag) |

ArgoCD 3.5.6 UI behaviour: labels are **filters only** (sidebar `LABELS`,
multiple tokens are AND-ed); sorting is limited to Name, Created At and
Synchronized, and there is no label grouping. Bookmarkable filtered views use
the URL query parameter (comma-separated, URL-encoded selectors):

```text
/applications?labels=homelab.example.com%2Fcategory%3Dadmin
/applications?labels=homelab.example.com%2Fcategory%3Dpersonal
/applications?labels=homelab.example.com%2Fexposure%3Dpublic,homelab.example.com%2Finterface%3Dweb
/applications?labels=homelab.example.com%2Fstate%3Dstateful&view=list
```

Other URL filters: `health`, `sync`, `proj`, `namespace`, `cluster`, `search`,
`annotations`, `showFavorites=true`, `view=list|tiles|summary`. Favorites are
personal; use labels for shared taxonomy. CLI uses the same labels with
Kubernetes selector syntax:

```bash
argocd app list -l homelab.example.com/category=personal,homelab.example.com/state=stateful
argocd app sync -l homelab.example.com/exposure=public
```

## Optional: instance values (public, non-secret)

Real domains and public flags belong in `k8s-apps`, not in the app repo's
example manifests. Add an inline Kustomize patch under `spec.source.kustomize`
(or in the matching child Application when using an app-of-apps):

```yaml
    kustomize:
      patches:
        - target:
            group: apps
            version: v1
            kind: Deployment
            name: __APP__
          patch: |-
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: __APP__
            spec:
              template:
                spec:
                  containers:
                    - name: __APP__
                      env:
                        - name: PUBLIC_URL
                          value: https://__PUBLIC_HOST__
```

The example patches `PUBLIC_URL` from `.env.gitops`; adapt the env name. Keep
large/multi-environment config in a proper config repo or Helm values, not in
`kustomize.patches`.

## Optional: runbook hints in `spec.info`

Hints for humans belong in `spec.info` (readable in the ArgoCD UI). Do **not**
use `metadata.annotations` for runbooks: ArgoCD renders tracking/last-applied
annotations into one unreadable blob. Add only what applies:

```yaml
  info:
    - name: Required Secret
      value: >-
        __APP__-secrets in namespace __NAMESPACE__ (created out of band). Without
        it the pod stays in CreateContainerConfigError. See
        templates/secrets/README.md in k8s-apps.
    - name: Create/update app Secret
      value: >-
        kubectl -n __NAMESPACE__ create secret generic __APP__-secrets
        --from-literal=APP_API_TOKEN='<token>' --dry-run=client -o yaml |
        kubectl apply -n __NAMESPACE__ -f -
    - name: Private image pull
      value: >-
        Private images only: gitea-pull docker-registry Secret in namespace
        __NAMESPACE__; its --docker-server must match the image host exactly.
    - name: Restart after Secret/ConfigMap change
      value: kubectl -n __NAMESPACE__ rollout restart deploy/__APP__
    - name: Runbook
      value: k8s-apps/doc/__APP__.md
```

## ArgoCD external links for Ingresses

ArgoCD derives the "URLs" links in the Application UI from Ingress rules and
only switches to `https://` when `spec.tls` is present. Ingresses on the vps25
Docker-Traefik edge deliberately omit `spec.tls` (TLS comes from Traefik
annotations), so ArgoCD would show an `http://` link. Hostless path Ingresses
(`class traefik`) additionally get the Traefik LB IP from the Ingress status.

Always set explicit link annotations on every Ingress:

```yaml
  annotations:
    argocd.argoproj.io/ignore-default-links: "true"
    link.argocd.argoproj.io/external-link: https://__PUBLIC_HOST__
```

For a hostless path route use the real path URL (e.g.
`https://k3s.example.com/__APP__/`). When the Ingress lives in an app-owned
repository, inject the annotations from the `k8s-apps` Application as inline
Kustomize patches (see `argocd/vps25/mittag.yaml` and `argocd/vps25/dwe.yaml`).

## Optional: ExternalSecret without ESO

`vps25` has no External Secrets Operator. If the app repo ships an
`ExternalSecret`, create the plain Secret out of band and strip the CR from the
sync with a Kustomize delete patch (otherwise sync fails with
`no matches for kind "ExternalSecret"`):

```yaml
    kustomize:
      patches:
        - target:
            group: external-secrets.io
            version: v1
            kind: ExternalSecret
            name: __APP__-secrets
          patch: |-
            $patch: delete
            apiVersion: external-secrets.io/v1
            kind: ExternalSecret
            metadata:
              name: __APP__-secrets
```

Details on pull/push credentials, app Secrets and cross-namespace options:
[`../../secrets/README.md`](../../secrets/README.md).

## Optional: sync order

Apps that must deploy before/after another app get a sync-wave annotation only
when ordering matters:

```yaml
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
```

## Repo credentials and troubleshooting

- For private Gitea app repos ArgoCD uses one machine user and a central
  `repo-creds` Secret (URL prefix, one SSH key) in namespace `argocd`, not
  per-repo deploy keys.
- `revision deploy must be resolved` together with
  `SSH_AUTH_SOCK not-specified` almost always means ArgoCD found no matching
  repo credential and fell back to the unavailable SSH agent; it is usually not
  a branch problem. Check Secret label `argocd.argoproj.io/secret-type=repo-creds`,
  URL prefix matching `repoURL`, key ownership, Gitea read access, then restart
  `argocd-repo-server` and hard-refresh. Details in `../../secrets/README.md`.

## Namespace ownership, Secrets and cleanup

- **Standard:** the cluster root app owns the Namespace in
  `k8s-apps/argocd/<cluster>/namespaces/` (see
  [`../../namespaces/README.md`](../../namespaces/README.md)). The Applications
  here do **not** set `CreateNamespace=true`; a missing central Namespace fails
  loudly instead of creating an unlabeled namespace. The root app applies the
  Namespace in wave `-10` before child Applications.
- The app manifests are namespace-neutral (no `metadata.namespace` in base);
  `destination.namespace` assigns the instance namespace. This allows multiple
  deployments of the same app repo in different namespaces without competing
  Namespace objects.
- The Namespace template carries
  `argocd.argoproj.io/sync-options: Prune=false,Delete=false`. Removing the
  Application or the Namespace manifest therefore leaves the Namespace and its
  out-of-band Secrets/PVCs intact (the root app shows `OutOfSync` if a Namespace
  manifest was removed; cleanup is manual). Stale namespaces/secrets should be
  reviewed and removed explicitly.
- **Optional exception:** an app-owned `deploy/` branch can deliberately own its
  Namespace (`namespace-app-owned.yaml.example`); then deleting/pruning the
  Application can remove the Namespace including Secrets and PVCs, and multiple
  instances in different namespaces conflict over the Namespace definition.
