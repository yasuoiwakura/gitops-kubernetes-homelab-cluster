---
id: LL-005
title: Gitea Actions Runner + BuildKit auf Kubernetes
status: approved
tags:
  - ci-cd
  - gitea-runner
  - buildkit
  - kubernetes
evidence:
  - file: doc/gitea-runner.md
  - file: base/gitea-runner/
  - file: base/buildkit/
  - file: overlays/vps25/gitea-runner/
  - file: overlays/vps25/buildkit/
  - file: argocd/vps25/gitea-runner.yaml
  - file: argocd/vps25/buildkit.yaml
  - file: doc/feature-tests.md
  - commit: eebed04
  - commit: 486b9c8
  - commit: a56328e
  - commit: 42913b6
  - commit: 9bbb73a
  - commit: 47ec5a4
  - commit: 1a5fb01
  - commit: d1e5c5d
  - commit: e3ab8c4
---

# LL-005 – Gitea Actions Runner + BuildKit

**Status:** approved

## Kurzfassung
Um meine Apps ohne manuelles Deployen + Refreshen zu hosten, hatte ich zwei Möglichkeiten:
- klassische CI/CD Pipeline - Programmdateien am Ziel tauschen
- Kubernetes GitOps - benötigt Docker Image bauen auch für interne Projekte.
Die Wahl fiel augrund des aktuellen Lernfokus auf eine  Kubernetes-Deployment-Strecke, mit dem bewussten Nachteil dass hier Overhead entsteht wenn jeder push auf dev ein Docker Image baut.

- Gitea Runner 5.x läuft mit dem **nativen Kubernetes-Backend**: jeder Job ist ein eigener, ephemerer Pod; kein Docker-in-Docker, keine privilegierten Job-Pods.
- Der erste Ansatz baute Images mit **rootless Buildah im Job-Pod**. Dieser Weg scheiterte an Seccomp/User-Namespace, Overlayfs/Mount-Propagation und Storage-Konfiguration und wurde zugunsten eines zentralen **BuildKit**-Daemons mit `buildx`-Remote-Driver verworfen.
- BuildKit ist die einzige privilegierte Komponente (`buildkit`-Namespace, OCI-Worker, 50-GiB-Cache). Es hat **keine gRPC-Authentifizierung**; die NetworkPolicy ist auf k3s-Flannel nur Dokumentation, weil Flannel Policies nicht durchsetzt.
- Gitea läuft auf demselben Host in Docker. Nach Endpoints, EndpointSlice und einem `socat`-Proxy-Pod spricht der Runner direkt das Docker-Bridge-Gateway an (Single-Node-Annahme, node-lokal).
- Die Manifeste und die Architekturentscheidung sind belegt. Die Session am 2026-12-12/13 bestätigte einen erfolgreichen Build und Registry-Push mit BuildKit; das Image war in den Gitea-Packages sichtbar. Ein formales Testprotokoll in `doc/feature-tests.md` fehlt weiterhin.
- Details zu App-owned Deployments und Registry-Secrets: LL-008; Namespace-Isolation und ArgoCD-`repo-creds`: LL-014.

## Ausgangslage
- Ziel: Gitea Actions für private Projekte nutzbar machen, vor allem für Docker-Image-Builds. Der Runner soll als Kubernetes-Workload auf `vps25` laufen.
- Scope-Leitplanke: Dieses Repo verwaltet nur Kubernetes/GitOps. Gitea selbst (Docker Compose, Registry, Reverse Proxy/Authentik, Disk-Limits) liegt außerhalb des Repos bzw. in einem read-only IaC-Repo (`doc/gitea-runner.md`).
- Ausgangsentscheidung in `eebed04`: Gitea Runner 5.x mit nativem Kubernetes-Backend, ephemere Job-Pods, keine privilegierten Container. Als Builder war zunächst **rootless Buildah** im Job-Pod vorgesehen:
  - Job-Pod mit `hostUsers: false`, UID/GID 1000, `BUILDAH_ISOLATION=chroot` (benötigte damals Kubernetes 1.33+).
  - Zwei Labels: `ubuntu-latest` und `buildah` (Job-Image `quay.io/buildah/stable:v1.40.1`).
  - Buildah-Storage als `emptyDir` mit 20 GiB und `storage.conf` (zunächst `overlay`).
- Gitea sollte intern über die Docker-Bridge erreicht werden, nicht über die öffentliche Domain mit Authentik-Forward-Auth. Die erste Fassung nutzte dafür einen `Service` ohne Selector plus manuelles `Endpoints`-Objekt auf das Bridge-Gateway.

## Was wir gebaut/gemacht haben

### 1. Runner-Grundgerüst
- `base/gitea-runner/` enthält Namespace, ServiceAccount, namespaced RBAC, zwei ConfigMaps, Headless Service und StatefulSet (`base/gitea-runner/kustomization.yaml`).
- **Namespace `gitea-runner`** enforce/audit/warn auf Pod Security `baseline`; laut Kommentar ist das die strengste Stufe, mit der das Runner-Image noch startet (`base/gitea-runner/namespace.yaml`).
- **RBAC** nur im eigenen Namespace: `pods` (create/get/list/delete), `pods/exec` (create/get), `pods/log` (get), `secrets` (create/delete) (`base/gitea-runner/rbac.yaml`). Kein cluster-weiter Zugriff.
- **StatefulSet `gitea-runner`**: Image `docker.io/gitea/runner:5.2.3`, 1 Replica, 1-GiB-PVC für `/data/.runner`, Pod-Requests 100m/128Mi, Limits 500m/512Mi, 5 GiB Ephemeral Storage, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, alle Capabilities gedroppt (`base/gitea-runner/statefulset.yaml`).
- **Registrierung**: Secret `gitea-runner-token` wird out-of-band angelegt (`kubectl -n gitea-runner create secret generic ...`), nicht in Git. Fehlt das Secret, schlägt der ArgoCD-Sync am StatefulSet fehl; das ist beabsichtigt. Der Runner wird möglichst auf Organisations-/User-Scope statt instanzweit registriert (`doc/gitea-runner.md`).
- **Runner-Konfiguration** (`base/gitea-runner/configmap-config.yaml`):
  - `runner.capacity: 1` (serialisierte Jobs), `timeout: 1h`, `shutdown_timeout: 2h50m`.
  - `terminationGracePeriodSeconds: 10800` (3h) im StatefulSet, damit ein Rolling Update einen laufenden Job beenden kann.
  - Cache: `enabled: true`, `retention: 72h`, `repo_size_limit: 2GB`, `size_limit: 5GB` im Runner-Pod-Ephemeral.
  - Job-Template: Requests 250m/1Gi/5Gi Ephemeral, Limits 3 CPU/3Gi/20Gi Ephemeral.
  - `GITEA_RUNNER_LABELS` im StatefulSet ist mit `runner.labels` in der ConfigMap synchron zu halten; Grund ist die Initial-Registrierung über das Entrypoint-Image.

### 2. Interner Gitea-Endpunkt: drei Varianten in kurzer Folge
- **`eebed04`**: `Service gitea` ohne Selector plus manuelles `Endpoints` auf das Docker-Bridge-Gateway.
- **`f8ea3f2`**: Umstellung auf ein explizites `EndpointSlice` (`discovery.k8s.io/v1`) mit `kubernetes.io/service-name: gitea`.
- **`25282a4`**: Ersatz durch einen `socat`-Proxy-Pod `gitea-bridge` (`alpine/socat:1.8.1.3`) hinter einem `Service` mit Selector. Begründung im Commit/Manifest: ArgoCD schließt `Endpoints`/`EndpointSlice` standardmäßig aus (`ExcludedResourceWarning`); ein Service mit Selector bekommt sein EndpointSlice von Kubernetes selbst.
- **`47ec5a4`**: `gitea-bridge` und `EndpointSlice` komplett entfernt. Runner und Job-Pods nutzen direkt `GITEA_INSTANCE_URL=http://172.17.0.1:3000` über das Docker-Bridge-Gateway. Voraussetzung: Gitea publiziert Port 3000 auf dieser Adresse (manuelle Änderung im read-only IaC-Repo, außerhalb dieses Repos). Kein Service, kein Proxy-Hop, weniger Objekte und Fehlerpunkte; Preis: hardcodierte, node-lokale Adresse, die nur im Single-Node-Cluster mit Gitea auf demselben Host funktioniert.
- Die diskutierten Alternativen: (A) direkter Bridge-Zugriff, (B) Service + Proxy-Pod, (C) Service + EndpointSlice mit angepasster ArgoCD-Exclusion, (D) Gitea selbst nach Kubernetes migrieren, (E) VPN/Service für Multi-Node.

### 3. Buildah-Versuch und Wechsel zu BuildKit
- Zwischenstände des Buildah-Wegs:
  - `486b9c8`: `seccompProfile: RuntimeDefault` aus dem Job-Pod-Template entfernt, weil Buildah `unshare(CLONE_NEWUSER)` braucht. Explizites `Unconfined` bleibt wegen Pod Security `baseline` verboten.
  - `a56328e`: Buildah-Storage-Treiber von `overlay` auf `vfs` umgestellt, nachdem Overlayfs im User-Namespace mit `failed to make mount private ... permission denied` scheiterte. VFS ist langsamer und verbraucht mehr Plattenplatz.
  - `42913b6`: `storage.conf` nicht mehr nach `/etc/containers/storage.conf`, sondern in die User-Home-Konfiguration (`/home/build/.config/containers`) gemountet, weil rootless Buildah die User-Config zuerst liest.
- **`9bbb73a`** („buildkit (best practice) replaces buildah/gitea-runner“): Buildah-Ansatz komplett entfernt (`configmap-buildah-storage.yaml`, `buildah`-Label, `hostUsers`, Job-SecurityContext, `emptyDir`). Stattdessen:
  - Neuer Namespace `buildkit` mit Pod Security `privileged`, isoliert; laut Kommentar dürfen dort keine anderen Workloads laufen (`base/buildkit/namespace.yaml`).
  - Deployment `buildkitd` mit `moby/buildkit:v0.34.2`, `strategy: Recreate`, `automountServiceAccountToken: false`, `privileged: true`, Readiness/Liveness über `buildctl debug workers`, Requests 500m/1Gi, Limits 4 CPU/8Gi, 50-GiB-PVC `buildkitd-cache` auf `/var/lib/buildkit` (`base/buildkit/deployment.yaml`, `base/buildkit/pvc.yaml`).
  - Service `buildkitd.buildkit.svc.cluster.local:1234` (gRPC) (`base/buildkit/service.yaml`).
  - `buildkitd.toml`: gRPC auf Unix-Socket und `tcp://0.0.0.0:1234`, OCI-Worker aktiv, `networkMode = "host"`, GC `reservedSpace = 20%`, `maxUsedSpace = 80%`, `minFreeSpace = 10%`, `max-parallelism = 4`, containerd-Worker deaktiviert (`base/buildkit/configmap.yaml`).
  - NetworkPolicy erlaubt Ingress auf TCP 1234 nur von Job-Pods aus Namespace `gitea-runner` mit Labels `app.kubernetes.io/name=gitea-runner`, `app.kubernetes.io/component=job` (`base/buildkit/networkpolicy.yaml`). Im Manifest explizit kommentiert: Auf k3s Flannel ist das reine Dokumentation.
  - Overlay `overlays/vps25/buildkit/patches/configmap.yaml` ergänzt `[registry."172.17.0.1:3000"] http = true, insecure = true` für die Gitea-Registry über HTTP.
  - ArgoCD-Application `argocd/vps25/buildkit.yaml` mit `sync-wave: "-1"` (BuildKit vor Runner), automatischem Sync/Prune/SelfHeal und `CreateNamespace=true`; Runner-Application `argocd/vps25/gitea-runner.yaml` ebenfalls automatisch.
  - Runner-Config setzt `BUILDKIT_HOST=tcp://buildkitd.buildkit.svc.cluster.local:1234` als Job-Env; Job-Requests wurden von 500m auf 250m CPU reduziert.
  - Dokumentierter Workflow: Node-Actions `docker/setup-buildx-action@v4` mit `driver: remote` und `endpoint: ${{ env.BUILDKIT_HOST }}`, `docker/login-action@v3`, `docker/build-push-action@v6` mit `push: true` (`doc/gitea-runner.md`).

### 4. Registry-Pull-Secrets und app-owned Deployments (Doku)
- `1a5fb01` ergänzt in `doc/gitea-runner.md`: User-weiter Gitea-PAT mit Scope `read:package`, daraus pro Namespace ein `docker-registry`-Secret `gitea-pull` und `imagePullSecrets` im Deployment. Secret-Werte gehören nicht in Labels/Annotations; ein Hinweis wie `example.com/required-secrets` ist nur UI-Hilfe und wird nicht erzwungen.
- App-owned Deployments: CI baut/pusht das Image, pinnt den unveränderlichen Digest im Overlay und force-pusht einen generierten `deploy`-Branch; ArgoCD braucht Leserecht (Read-only-Deploy-Key oder dedizierter Machine-User als `repo-creds`), der `deploy`-Branch darf nicht geschützt oder manuell bearbeitet werden (`doc/gitea-runner.md`, `d1e5c5d`, `e3ab8c4`). Details gehören zu LL-008.

## Was schiefging / Erkenntnisse
- **Buildah im Job-Pod war kein generischer Weg.** Der User-Namespace funktionierte laut Handoff, aber Overlayfs/Mount-Propagation scheiterte (`failed to make mount private` / `remount / permission denied`). Zusätzlich waren Seccomp-Anpassung, `vfs`-Fallback und User-Home-Storage-Pfad nötig. Der Wechsel zu BuildKit beseitigte diese Job-Pod-Sonderlogik, verlagert aber Privilegien in einen zentralen Daemon.
- **Privilegien verschieben statt verschwinden.** BuildKit ist privilegiert und der Trust Boundary; die Job-Pods bleiben unprivilegiert. Der gRPC-Port hat keine Authentifizierung, lauscht aber im BuildKit-Template auf `0.0.0.0:1234`. Die NetworkPolicy schützt nur, wenn die CNI sie durchsetzt; auf k3s-Flannel ist sie wirkungslos. Als Optionen sind Calico/Cilium, BuildKit-mTLS oder ein dedizierter Build-Node/VM notiert.
- **ArgoCD und EndpointSlices.** ArgoCD ignorierte das manuelle EndpointSlice; der `socat`-Proxy löste das, kostete aber einen zusätzlichen Pod und Hop. Die direkte Bridge-Adresse ist einfacher, aber single-node-spezifisch. Ein Multi-Node-Cluster bräuchte Service/Proxy, VPN oder stabile interne Adresse.
- **`.runner`-Pitfall.** Nach der Registrierung steht die Gitea-URL in `/data/.runner`. `GITEA_INSTANCE_URL` zu ändern oder den Pod neu zu starten reicht nicht; die Datei muss angepasst/gelöscht oder die Registrierung/PVC neu aufgebaut werden. Ein gelöschtes StatefulSet löscht das PVC nicht; alte Runner-Einträge in Gitea bleiben offline stehen und müssen aufgeräumt werden.
- **HTTP-Registry und remote BuildKit.** Die Gitea-Registry ist intern per HTTP erreichbar; BuildKit braucht dafür `http = true` und `insecure = true`. `docker login` kann trotzdem HTTPS versuchen, deshalb ist als Workaround eine manuell geschriebene Docker-Config dokumentiert. Mit remote BuildKit funktionieren `load: true` plus separates `docker push` nicht; BuildKit pusht das Image selbst. Docker-Actions (`runs.using: docker`) und `docker://`-Steps unterstützt das native Kubernetes-Backend nicht, Node-Actions wie `docker/setup-buildx-action` und `docker/build-push-action` schon (`doc/gitea-runner.md`).
- **Secret-Hygiene.** Der User-weite Registry-PAT kann alle Packages lesen, auf die der User Zugriff hat; das Kubernetes-Secret gilt aber pro Namespace. Empfohlen ist ein separates read-only Token pro Cluster statt Wiederverwendung des CI-Push-Tokens (`doc/gitea-runner.md`).
- **Doku-Fläche vs. tatsächlicher Betrieb.** Frühe Projektnotizen bezeichneten den Stand als „Skelett im Repo, Deployment noch nicht verifiziert“; später bestätigte die Session am 2026-12-12/13 einen erfolgreichen Build und Registry-Push. `README.md` führt Runner und `vps25`-Onboarding noch als 🚧. In `doc/feature-tests.md` gibt es weiterhin kein formales Testprotokoll für `vps25`, Runner oder BuildKit.

## Evidenz (Commits/Dateien)
- **Commits:**
  - `eebed04` – initialer Kubernetes-Runner mit Buildah, Service/Endpoints, Doku und Projektnotizen.
  - `f8ea3f2`, `25282a4`, `47ec5a4` – EndpointSlice, `gitea-bridge`-Proxy, direkter Docker-Bridge-Zugriff.
  - `486b9c8`, `a56328e`, `42913b6` – Buildah-Fixes (Seccomp, `vfs`, User-Home-Storage-Config).
  - `9bbb73a` – Buildah entfernt, zentrales BuildKit + `buildx` remote eingeführt.
  - `1a5fb01` – imagePullSecret-/PAT-Doku.
  - `d1e5c5d`, `e3ab8c4` – App-owned Deployment und `repo-creds`-Konvention (Doku).
  - App-Repo `mittag` (extern): `79e5cc3` (BuildKit-Workflow), `ac379a5` (relative Assets/Root-Path), `6c78ef4` (GitOps-Integration), `63beb83` (getrennte `build`-/`deploy`-Jobs).
- **Dateien:**
  - Runner: `base/gitea-runner/statefulset.yaml`, `configmap-config.yaml`, `configmap-env.yaml`, `rbac.yaml`, `namespace.yaml`, `service.yaml`, `serviceaccount.yaml`, `kustomization.yaml`; `overlays/vps25/gitea-runner/patches/configmap-env.yaml`; `argocd/vps25/gitea-runner.yaml`.
  - BuildKit: `base/buildkit/deployment.yaml`, `configmap.yaml`, `networkpolicy.yaml`, `namespace.yaml`, `pvc.yaml`, `service.yaml`, `kustomization.yaml`; `overlays/vps25/buildkit/patches/configmap.yaml`; `argocd/vps25/buildkit.yaml`.
  - Doku: `doc/gitea-runner.md`, `doc/feature-tests.md`, `README.md`, `SPEC.md`.

## Öffentliche Evidenz (GitHub)

Seit Commit `6bc5da7` (2026-12-15) sind die zugehörigen Manifeste und die Doku im öffentlichen Export enthalten:
- `base/gitea-runner/`, `base/buildkit/` und die Overlays/Applications unter `overlays/vps25/` bzw. `argocd/vps25/`
- `doc/gitea-runner.md`

Die oben genannten Commit-Hashes (`eebed04`, `9bbb73a`, …) sind Herkunftsnachweise aus der nicht-öffentlichen Entwicklungshistorie; die öffentliche Evidenz sind die Dateien im öffentlichen Repo seit `6bc5da7`.

## Offene Fragen / noch zu verifizieren
- Ist BuildKit auf `vps25` tatsächlich gesund (`kubectl -n buildkit get pods,svc,pvc`, `buildctl debug workers`)? Existiert der 50-GiB-PVC und wird der Cache genutzt?
- Lief ein Workflow mit `runs-on: ubuntu-latest` erfolgreich durch: `setup-buildx-action` remote, `build-push-action`, Registry-Push? Wurden Job-Pods danach sauber gelöscht?
- Der App-Workflow im Repo `mittag` wurde auf `buildx` remote umgestellt (`79e5cc3`, `ac379a5`) und baute/pushte in der Session erfolgreich; ein formales Laufprotokoll in `doc/feature-tests.md` fehlt.
- Hat der Buildah-Weg mit `vfs` jemals ein Image erfolgreich gebaut, oder wurde vorher abgebrochen? Belegt sind nur die Fehlerbilder und der Wechsel.
- Ist auf `vps25` noch Flannel aktiv, sodass die BuildKit-NetworkPolicy nicht greift? Welche Isolation wurde entschieden (Calico/Cilium, mTLS, dedizierter Builder)?
- Ist die Gitea-Portbindung auf das Docker-Bridge-Gateway außerhalb dieses Repos umgesetzt? Ist das Bridge-Gateway wirklich die Default-Adresse?
- Läuft die öffentliche Registry ohne Forward-Auth und mit TLS? Sind Packages-Limit/Cleanup-Regeln außerhalb des Repos gesetzt?
- Hat das Job-Pod-Template effektiv unprivilegierte Rechte? Das Namespace-`baseline` verhindert privilegierte Pods, erzwingt aber kein `runAsNonRoot`; im aktuellen Job-Template steht kein expliziter `securityContext`.

## Interview-/Explain-back-Fragen
1. Warum braucht der Gitea Runner kein Ingress und kein TLS-Zertifikat, und wann gilt der direkte Bridge-Zugriff trotzdem nicht mehr?
2. Warum wurde Buildah im Job-Pod verworfen? Nenne mindestens zwei konkrete Fehlerbilder und welche Workarounds vorher probiert wurden.
3. Warum ist BuildKit privilegiert, und welche Schutzmaßnahmen wirken auf k3s-Flannel tatsächlich – welche nur auf dem Papier?
4. Was passiert nach der ersten Runner-Registrierung, wenn man `GITEA_INSTANCE_URL` ändert? Warum reicht ein Pod-Restart nicht?
5. Warum kann man mit remote BuildKit nicht `load: true` und danach `docker push` nutzen?
6. Welche Aussagen in diesem Projekt sind durch Codemanifeste belegt, welche nur dokumentiert, und welche sind noch nicht verifiziert?
