# Deploy-Branch CI Templates

Optional CI add-on for application repositories that build their own image.
Both workflows implement the canonical generated-branch contract from
[`../README.md`](../README.md#contract-for-a-generated-deploy-branch); this
file only covers provider specifics and the generated overlay.

Copy commands including hidden `.github`/`.gitea` directories and the
placeholder table are in [`../README.md`](../README.md). Rename
`deploy/overlays/__CLUSTER__` and replace `__CLUSTER__` in the workflow's
`kustomization` path.

| App repo | Workflow to copy | Image registry |
|---|---|---|
| Public GitHub | `github/.github/workflows/build-deploy.yml` → `.github/workflows/build-deploy.yml` | GHCR |
| Private Gitea + BuildKit | `gitea/.gitea/workflows/build-deploy.yml` → `.gitea/workflows/build-deploy.yml` | Gitea registry |

## Generated overlay (both providers)

CI copies only `deploy/` from the built `main` commit to the orphan `deploy`
branch and pins the digest. Example for the private Gitea/BuildKit case:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
images:
  - name: cr.example.com/__OWNER__/__REPO__
    # pinned 2026-12-16T12:00:00Z: commit abcdef123456 on branch main
    digest: sha256:<64-hex-digest>
```

`images[].name` is the **pull host** (`cr.example.com` on vps25) referenced by
Kubernetes; the private Gitea workflow pushes to the **push endpoint** taken
from the Gitea Actions variable `REGISTRY_PUSH_HOST` (user/org variable default,
repository variable overrides). For the private Gitea registry both are the same
registry, so the pushed and pulled manifest digest is identical. Do not replace
the pull host with the push host in the overlay. `cr.example.com` is redundant
to the Gitea Actions variable `REGISTRY_PULL_HOST` (authoritative, may change
remotely): the build job validates that the variable exists and matches the
overlay/base image references; it never falls back to the repo value. Public
GitHub/GHCR has one host: `ghcr.io/__OWNER__/__REPO__`.

## GitHub variant (public repo, GHCR)

- `GITHUB_TOKEN` with `packages: write` pushes; no registry Secret is needed.
  Public GHCR packages need **no** `imagePullSecret`; private packages need a
  `ghcr-pull` `docker-registry` Secret in `__NAMESPACE__` with a PAT having
  `read:packages` (`../secrets/README.md`).
- `test` job is a placeholder; replace the `TODO` command with real tests/lint
  (or remove the job and `needs: test`).
- Actions are pinned to commit SHAs with version comments.
- Pushes/tags build images; only `main` pushes/dispatch move `deploy`. Provenance
  and SBOM are enabled for non-PR pushes.

## Gitea variant (private repo, BuildKit + Gitea registry)

- Requires the Gitea Actions runner on `vps25` with native Kubernetes job pods
  and the central BuildKit daemon (documented in the `k8s-apps` repo:
  `doc/gitea-runner.md`). Job pods are unprivileged; Node actions such as
  `docker/setup-buildx-action` and `docker/build-push-action` work with the
  remote driver. Docker actions (`runs.using: docker`, `docker://` steps) are
  not supported.
- Required Gitea Actions configuration (not in Git):
  - Variable `REGISTRY_PUSH_HOST` = internal registry push endpoint `host:port`
    (plain HTTP). Define it as a user/organization variable for the default;
    a repository variable with the same name overrides it for special cases.
    The workflow reads `${{ vars.REGISTRY_PUSH_HOST }}` and has no fallback.
  - Variable `REGISTRY_PULL_HOST` = public registry pull host (vps25:
    `cr.example.com`). Redundant to the literal in the templates/manifests; the
    variable is authoritative and may change remotely. The workflow reads
    `${{ vars.REGISTRY_PULL_HOST }}`, has no fallback, and validates the overlay
    and base Deployment image references against it.
  - Secret `REGISTRY_TOKEN` = Gitea PAT with scope `write:package` (never the
    `read:package` pull token).
  The build job validates all three in preflight/validation steps and fails
  before building with a specific error naming the missing/mismatched value.
- `provenance: mode=max` and `sbom: true` are set on the build step: BuildKit
  attaches SLSA provenance and an SPDX SBOM to the pushed image index.
  `mode=max` records build-arg values, so never pass secrets as build-args.
  If the Gitea registry rejects attestation manifests, set both to `false`
  (see `../SBOM-WORKFLOW-PROPOSAL.md` for V0/V1 options).
- Because the internal push endpoint is plain HTTP, the workflow writes
  `~/.docker/config.json` manually instead of `docker login` trying HTTPS.
  BuildKit is configured with `[registry."<push-host>"] http = true,
  insecure = true` and pushes the image itself (`push: true`; no `load: true` +
  separate push).
- Deploy job needs `contents: write`. If the Gitea Actions token cannot push
  (`403`), enable `contents: write` for Actions in repo settings or use a
  PAT-backed Secret as documented in the operating notes.
- Replace `BUILDKIT_HOST` (vps25 default shown; adapt if your BuildKit Service
  differs) and `actions@__GIT_HOST__` in the workflow; configure the variable
  and secret above.
- Actions use tested major tags (`@v4`, `@v6`) here because the Gitea Actions
  runner resolves Node actions via them; the GitHub variant pins SHAs. Pin
  SHAs in the Gitea workflow too if your runner/Gitea mirror resolves them and
  after verification.

## Template placeholders

The full placeholder/rename table is in [`../README.md`](../README.md). In the
workflows specifically: `__CLUSTER__`, `__GIT_HOST__`, `__APP__` (image
labels), and the test `TODO` step. The Gitea workflow additionally expects the
Actions variables `REGISTRY_PUSH_HOST` and `REGISTRY_PULL_HOST` plus Secret
`REGISTRY_TOKEN` (not file placeholders). In the overlay: `__OWNER__`, `__REPO__`,
`__CLUSTER__`; the pull host is the concrete vps25 value `cr.example.com`
(remote-authoritative via `REGISTRY_PULL_HOST`).
