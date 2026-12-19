# Namespace Ownership and Pod Security

**Standard: the cluster root app owns Namespaces.** The root app in `k8s-apps`
(e.g. `argocd/vps25` via `argocd/root.vps25.yaml`) uses a Directory source with
`recurse: true` and manages plain YAML next to its `Application` CRs. It already
does this for `Ingress`/`IngressClass`; a `kind: Namespace` manifest works the
same way, no Kustomize required.

## Root-app ownership (standard)

- Copy `namespace.yaml` to
  `k8s-apps/argocd/<cluster>/namespaces/<namespace>.yaml` and replace
  placeholders. The root app syncs all Namespace manifests together.
- The template sets `argocd.argoproj.io/sync-wave: "-10"` (before child
  Applications, which default to wave `0`; infrastructure apps such as BuildKit
  use `-1`) so the Namespace is applied before child `Application` CRs and
  workloads.
- App-owned deploy branches deliver only namespaced workloads, never a
  `Namespace` object, and their manifests are **namespace-neutral** (no
  `metadata.namespace` in base; the ArgoCD `destination.namespace` supplies the
  instance namespace). This allows multiple deployments of the same app repo in
  different namespaces without competing Namespace objects; each instance gets
  its own central Namespace manifest + Application.
- Child Applications do **not** use `CreateNamespace=true`; a missing central
  Namespace fails the sync loudly instead of silently creating an unlabeled
  namespace.
- Sync waves in a parent app order the parent's own resources; they do not wait
  for child workloads to become healthy (cross-Application ordering needs
  Application health assessment/custom Lua or ApplicationSet Progressive Sync).
  For creating a Namespace before child `Application` CRs, wave `-10` plus
  ArgoCD's kind ordering (Namespace before custom resources) is sufficient.
  ArgoCD issue #24212 reports a UI display quirk for waves in app-of-apps;
  verify the first sync in the sync plan.
- The `Namespace` is cluster-scoped; its absence of `metadata.namespace` is
  expected even though the root Application's destination is `argocd`.

## Protection against accidental Namespace/Secret deletion

The Namespace template carries:

```yaml
annotations:
  argocd.argoproj.io/sync-options: Prune=false,Delete=false
```

Consequences:
- Removing the Namespace manifest from Git does **not** prune the Namespace;
  the root app shows `OutOfSync` (`PruneSkipped`) as a deliberate reminder.
- Deleting/cascading the Application does **not** delete the Namespace.
- Out-of-band Secrets (`<app>-secrets`, `gitea-pull`) and PVCs inside the
  Namespace survive when the app is removed. Cleanup is manual:
  review/rotate/remove Secrets, delete the Namespace explicitly when no longer
  needed, then both the Namespace and its contents are gone. Do not leave stale
  namespaces/secrets indefinitely without reviewing them.
- If you prefer confirmation instead of hard no-prune, `Prune=confirm` /
  `Delete=confirm` require an explicit UI/CLI confirmation before ArgoCD deletes
  the Namespace; the template defaults to the stronger `Prune=false,Delete=false`
  because cleanup effort is accepted manually.

## Optional exception: app-owned Namespace

If an app repository should manage its own Namespace, copy
`namespace-app-owned.yaml.example` to `deploy/base/namespace.yaml` and add it to
`deploy/base/kustomization.yaml`. This is an explicit exception, not the
default. Risks:
- The app repo owns a cluster-scoped object; deleting/pruning the Application
  can delete the Namespace and everything inside it if protections are removed.
- Multiple deployments of the same app repo in different namespaces conflict
  over the Namespace definition (defeating namespace-neutral multi-instance
  deployments).
- The example keeps the same protection annotations so Secrets/PVCs are not
  auto-deleted by ArgoCD; cleanup remains manual.

## Pod Security levels

Kubernetes Pod Security Admission labels on the Namespace:

| Level | Use |
|---|---|
| `restricted` | Best default for hardened apps that satisfy non-root/read-only/drop-all etc. |
| `baseline` | Pragmatic default for most upstream images; still blocks privileged, hostPath, hostNetwork. |
| `privileged` / enforce label omitted | Only for workloads that genuinely need hostPath/privileged/host-network (e.g. Docker-socket proxy, node agents). Accept the risk explicitly. |

`baseline` with `enforce` blocks `hostPath`-using or privileged pods. For such a
dedicated app namespace (e.g. a Docker-socket proxy needing
`/var/run/docker.sock`), switch explicitly to `enforce: privileged` (or omit
`enforce`) while keeping `audit`/`warn` at `restricted` or `baseline` so
violations remain visible/logged; document why and keep foreign workloads out of
that namespace. Do not copy the default namespace template unchanged and expect
`hostPath` pods to run. Keep the `app.kubernetes.io/name: __APP__` label; never
put Secret values in labels/annotations.
