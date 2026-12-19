# App Templates

Copy-paste starting points for deploying applications to Kubernetes. The
templates are split by concern: manifests for any container image, optional CI
for a generated `deploy` branch, root-app-owned namespaces, and registry
pull/push credentials.

## Pick the pieces you need

| Situation | Manifests | Deploy-branch CI | Registry secrets |
|---|---|---|---|
| Plain Docker image (upstream/third-party), no own image build | `app/`, central namespace | – | only if the image is private (`secrets/`) |
| App repo builds its own image, public GitHub + GHCR | `app/` | `deploy-branch/github/` | none for a public GHCR package; `secrets/` if private |
| App repo builds its own image, private Gitea + BuildKit + Gitea registry | `app/` | `deploy-branch/gitea/` | pull: `gitea-pull`; push: Actions variable `REGISTRY_PUSH_HOST` + Secret `REGISTRY_TOKEN` (`secrets/`) |

**App-owned is optional.** It only describes where the manifests live and who
publishes the image digest: an application repository publishes a generated
`deploy` branch with an immutable digest, and ArgoCD tracks that branch. A
plain Docker image uses the same `app/` skeleton without CI, pins tag+digest
manually, and its Application lives in `k8s-apps` (`application-central.yaml`).

## Folder map

```text
templates/
├── README.md                         # this file: selection, placeholders, copy recipes, contract
├── SBOM-WORKFLOW-PROPOSAL.md         # proposal: SBOM/attestation/embedded-SBOM steps for both CI templates
├── namespaces/                       # namespace ownership + Pod Security guidance
│   ├── README.md
│   ├── namespace.yaml                # standard: root app owns it in argocd/<cluster>/namespaces/
│   └── namespace-app-owned.yaml.example  # optional/risky app-owned exception
├── app/                              # manifests for any container image
│   ├── README.md
│   ├── compose.yml                   # optional local/dev reference (never applied by ArgoCD)
│   ├── .env.example                  # optional local compose secrets (never commit .env)
│   ├── deploy/
│   │   ├── base/                     # deployment, service, .env.gitops, optional PVC/Ingress examples
│   │   └── overlays/__CLUSTER__/     # overlay + single images: entry CI pins (rename __CLUSTER__)
│   └── argocd/
│       ├── README.md                 # optional snippets: spec.info, instance patches, ExternalSecret delete
│       ├── application-app-owned.yaml
│       └── application-central.yaml
├── deploy-branch/                    # optional CI add-on: build, push, publish deploy branch
│   ├── README.md
│   ├── github/.github/workflows/build-deploy.yml
│   └── gitea/.gitea/workflows/build-deploy.yml
└── secrets/
    └── README.md                     # pull/push credentials, app Secrets, cross-namespace options
```

## Contract for a generated `deploy` branch

This is the canonical description; other docs and workflows refer here.

- The app repo's `main` holds source and deployable manifests under `deploy/`.
  The `deploy` branch is a **generated artifact** of CI and contains only
  `deploy/` from the built commit (orphan branch, force-pushed).
- CI builds/tests, pushes the image, reads the **immutable digest**, and pins it
  in `deploy/overlays/__CLUSTER__/kustomization.yaml` with a provenance comment.
  ArgoCD tracks `targetRevision: deploy`, path `deploy/overlays/__CLUSTER__`.
- Never edit `deploy` by hand and do **not** protect it or block force pushes.
- Build/push and Git write-back are separate jobs: build has `contents: read`
  plus the registry push token; deploy has `contents: write` and no registry
  token. A stale run checks that `origin/main` still points at the built commit
  before pushing.
- Synced manifests never contain mutable tags (`:latest`) or secret values.
  Real instance values are patched in the ArgoCD Application in `k8s-apps`, not
  in the app repo or the generated branch.
- Plain Docker images skip this contract: pin tag+digest manually in the overlay
  (or `image:` in the Deployment) and keep manifests in `k8s-apps`.

## Placeholders and rename table

Templates use unambiguous uppercase placeholders instead of the word `app`, so
blind search-and-replace cannot hit `app.kubernetes.io/*` labels or filenames.
The Kubernetes pull host is concrete `cr.example.com` (vps25) in the templates;
it is redundant to the Gitea Actions variable `REGISTRY_PULL_HOST`
(authoritative, may change remotely). The workflow fails if the variable is
missing or differs from the repo value — it never silently falls back to the
repo literal. Replace every token after copying:

| Placeholder | Meaning / example |
|---|---|
| `__APP__` | App/resource/container name, lowercase DNS label (e.g. `mittag`) |
| `__NAMESPACE__` | Instance namespace assigned by ArgoCD `destination.namespace`; owned by the root app (often same as `__APP__`) |
| `__CLUSTER__` | Cluster overlay name and directory (e.g. `vps25`); rename the folder `deploy/overlays/__CLUSTER__` too |
| `__OWNER__` | Registry/Git owner or namespace (e.g. `OWNER`) |
| `__REPO__` | Repository and image name (e.g. `EXAMPLE`) |
| `__GIT_HOST__` | Git server host for ArgoCD URLs and Actions committer e-mail (e.g. `git.example.com`) |
| `__PUBLIC_HOST__` | Public app hostname for the optional host Ingress (e.g. `app.example.com`) |
| `__CERT_RESOLVER__` | Certresolver configured on the Docker-Traefik edge (vps25) |
| `__EXPOSURE__` | ArgoCD label `.../exposure`: `public`, `internal`, or `cluster-only` |
| `__INTERFACE__` | ArgoCD label `.../interface`: `web`, `api`, `worker`, `datastore`, or `config` |
| `__STATE__` | ArgoCD label `.../state`: `stateful` or `stateless` |
| `__CATEGORY__` | ArgoCD label `.../category`: `infra`, `dev`, `admin`, or `personal` |

Do **not** rename label keys such as `app.kubernetes.io/name`; only the
placeholders above are renamed.

The private Gitea workflow's registry hosts are driven by Gitea Actions
variables and are not file placeholders:
- `REGISTRY_PUSH_HOST` = internal push endpoint (user/org default, repo
  override allowed); `REGISTRY_TOKEN` = Actions Secret (PAT `write:package`).
- `REGISTRY_PULL_HOST` = public pull host (vps25: `cr.example.com`). This value
  is also committed concretely in the templates/manifests for LLM and developer
  context, but the variable is authoritative. The workflow has no fallback to
  the repo value: it fails with a specific error if the variable is missing or
  if the overlay/base Deployment image host does not match it. If the value is
  changed remotely, update the repo literals too.
Both hosts point to the same Gitea registry, so the manifest digest is identical.

## Copy recipes (hidden files included)

Run from the `k8s-apps` repo root. Directory copies (`cp -a dir/. dest/`) include
hidden files like `.env.gitops`, `.gitea/` and `.github/`; `cp app/*` would miss
them.

```bash
# App-owned, private Gitea + BuildKit + Gitea registry
TARGET=/path/to/app-repo
mkdir -p "$TARGET/deploy" "$TARGET/.gitea"
cp -a templates/app/deploy/. "$TARGET/deploy/"
cp -a templates/app/compose.yml templates/app/.env.example "$TARGET/"
cp -a templates/deploy-branch/gitea/.gitea/. "$TARGET/.gitea/"
mv "$TARGET/deploy/overlays/__CLUSTER__" "$TARGET/deploy/overlays/vps25"
# Then replace remaining placeholders in "$TARGET/deploy" and "$TARGET/.gitea".
# cr.example.com is already concrete; the Gitea variable REGISTRY_PULL_HOST is
# authoritative and validated by CI.

# App-owned, public GitHub + GHCR: same, but copy the GitHub workflow:
# mkdir -p "$TARGET/.github" && cp -a templates/deploy-branch/github/.github/. "$TARGET/.github/"

# Central in k8s-apps (plain image or non-app-owned)
APP=example
CLUSTER=vps25
mkdir -p "base/$APP" "overlays/$CLUSTER/$APP"
cp -a templates/app/deploy/base/. "base/$APP/"
cp -a templates/app/deploy/overlays/__CLUSTER__/. "overlays/$CLUSTER/$APP/"
# Change resources in overlays/$CLUSTER/$APP/kustomization.yaml from
# "../../base" to "../../../base/$APP" (including the hidden .env.gitops copy).

# Standard: the cluster root app owns the Namespace. Copy one Namespace
# manifest per instance (namespace name may differ from the app name) to the
# root app's source directory, which is synchronized recursively:
mkdir -p "argocd/$CLUSTER/namespaces"
cp -a templates/namespaces/namespace.yaml "argocd/$CLUSTER/namespaces/$APP.yaml"
# Replace placeholders (__NAMESPACE__, __APP__, ...).
```

Copy the ArgoCD Application to `argocd/<cluster>/<app>.yaml` using
`application-app-owned.yaml` (branch `deploy`) or `application-central.yaml`
(`main`). The Namespace is owned by the root app for both variants; app
manifests remain namespace-neutral, so the same app repo can be deployed into
multiple namespaces by adding one central Namespace manifest + Application per
instance (with different `destination.namespace`/instance patches).

## Namespace ownership, Secrets and Pod Security

- **Standard: the cluster root app owns the Namespace.** Put plain YAML at
  `k8s-apps/argocd/<cluster>/namespaces/<namespace>.yaml` (from
  `namespaces/namespace.yaml`). The root app's Directory source with
  `recurse: true` picks it up alongside the `Application` CRs without Kustomize;
  `argocd/root.vps25.yaml` already works this way and manages other resources
  like `IngressClass`. The template sets `sync-wave: "-10"` (before child
  Applications in wave `0`, infrastructure apps like BuildKit at `-1`) so the
  Namespace is applied before child Application CRs. ArgoCD issue #24212 reports
  a UI display quirk for parent sync waves; verify the first sync order.
- **App-owned deploy branches are namespace-neutral:** they deliver only
  namespaced workloads, never a `Namespace` object. Base manifests omit
  `metadata.namespace`; the Application's `destination.namespace` assigns the
  instance namespace. This enables multiple deployments of the same app repo in
  different namespaces without competing Namespace definitions. Child
  Applications do **not** use `CreateNamespace=true`; a missing central
  Namespace fails loudly instead of creating an unlabeled one.
- **Secrets/PVCs survive app removal by default:** the Namespace template has
  `argocd.argoproj.io/sync-options: Prune=false,Delete=false`. Removing an app
  (its Application) leaves the Namespace and its out-of-band Secrets/PVCs
  intact. If the Namespace manifest itself is removed from Git, the root app
  shows `OutOfSync` (`PruneSkipped`) as a deliberate reminder. Cleanup is
  manual: review/rotate/remove stale Secrets and delete the Namespace explicitly
  when no longer needed (deleting the Namespace deletes everything inside).
- **Optional app-owned exception:** if an app repo should manage its own
  Namespace, copy `namespaces/namespace-app-owned.yaml.example` to
  `deploy/base/namespace.yaml` and add it to the app `kustomization.yaml`. Risks:
  the app repo owns a cluster-scoped resource, deletion/pruning can remove the
  Namespace and contents if protections are dropped, and multiple instances in
  different namespaces conflict over the Namespace definition. Not the default.
- **Pod Security:** the namespace templates default to `enforce: baseline`,
  which blocks `hostPath`, privileged, and host-network pods. For such a
  workload (e.g. a Docker-socket proxy) switch explicitly to
  `enforce: privileged` (or omit `enforce`) while keeping `audit`/`warn` at
  `restricted`/`baseline` for visibility, or use a dedicated namespace; see
  `namespaces/README.md`. Do not silently expect `baseline` to allow it.

## Secrets quick rules

- Kubernetes Secrets are namespace-scoped: `secretKeyRef`, `volumes.secret`
  and `imagePullSecrets` resolve only in the Pod's namespace. No built-in
  cross-namespace reference exists; see `secrets/README.md` for options and why
  RBAC is not a clean workaround.
- Private images need a per-namespace `docker-registry` Secret (`gitea-pull`)
  or node-level registry auth; the registry host must match the image
  reference exactly. Public GHCR packages need none.
- Gitea CI uses the Actions variable `REGISTRY_PUSH_HOST` (internal push
  endpoint, not a secret) and Secret `REGISTRY_TOKEN` (PAT scope
  `write:package`); GitHub uses `GITHUB_TOKEN` (`packages: write`). Neither is
  a Kubernetes Secret, and never reuse the pull token for pushes.
- App Secrets are created out of band in the app namespace. Pod annotation
  `example.com/required-secrets` and ArgoCD `spec.info` are hints only.
- ArgoCD repository credentials live centrally in namespace `argocd`
  (`repo-creds` URL prefix + machine user), not per app namespace.

## Pinning and references

- The GitHub workflow pins actions to commit SHAs with version comments. The
  Gitea workflow uses tested major tags (`@v4`, `@v6`) because the Gitea
  Actions runner resolves Node actions from them; pin SHAs there as well if
  your Gitea/runner mirror supports it and after verification.
- References such as `doc/gitea-runner.md`, `doc/lessons/LL-008-app-owned-deployments.md`
  and `doc/discord-matrix-link-cleaner.md` live in the `k8s-apps` repository,
  **not** inside copied app repositories/templates.

## New-app checklist

1. Pick plain-image/central or app-owned; copy the matching pieces with the
   recipes above (including hidden files).
2. Rename folder `deploy/overlays/__CLUSTER__` and replace all placeholders from
   the table, or copy the resources into `k8s-apps`. Add the central Namespace
   from `namespaces/namespace.yaml` to `argocd/<cluster>/namespaces/` (standard;
   or deliberately use the app-owned `namespace-app-owned.yaml.example`, risk
   documented above). SBOM/attestation options for the CI templates are
   proposed in [`SBOM-WORKFLOW-PROPOSAL.md`](SBOM-WORKFLOW-PROPOSAL.md) (not
   yet wired into the workflows).
3. Adapt probes, ports, resources and `securityContext` to the image; keep app
   manifests namespace-neutral (no `metadata.namespace` in base).
4. Decide Pod Security level on the central Namespace; add Secret refs and
   create Secrets out of band; uncomment `imagePullSecrets` only for private
   images. Namespace protection means removed apps leave Secrets/PVCs for manual
   cleanup.
5. Add the ArgoCD Application (`argocd/<cluster>/<app>.yaml`), optional ingress,
   instance patches and runbook hints (`app/argocd/README.md`).
6. For app-owned: add CI workflow; on Gitea configure Actions variable
   `REGISTRY_PUSH_HOST` (user/org default or repo override) and Secret
   `REGISTRY_TOKEN`, push `main`, verify the `deploy` branch carries the pinned
   digest, then sync ArgoCD.
7. Verify pods, health endpoint, logs, rollout restart after Secret/ConfigMap
   changes, and add a feature-test entry.
