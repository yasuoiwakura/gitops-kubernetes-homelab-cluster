---
id: LL-008
title: App-owned Deployments, CI/CD und Registry-Secrets
status: approved
tags:
  - gitops
  - ci-cd
  - argocd
  - secrets
  - registry
  - app-owned-deployments
evidence:
  - file: argocd/vps25/mittag.yaml
  - file: argocd/vps25/youtube-cleaner.yaml
  - file: doc/discord-matrix-link-cleaner.md
  - file: doc/gitea-runner.md
  - file: README.md
  - file: SPEC.md
  - commit: d30feb2
  - commit: d1e5c5d
  - commit: 1ec4c77
  - commit: e3ab8c4
  - commit: 1a5fb01
  - commit: 14758a0
  - commit: c136652
  - commit: e4c44cf
  - commit: 502d39b
  - commit: d2b6e27
---

# LL-008 – App-owned Deployments, CI/CD und Registry-Secrets

**Status:** approved

## Kurzfassung

Damit ein Softwareupdate im App-eigenen Repo auch einen instant GitOps-refresh auslöst, muss die jeweilige App in ArgoCD als Externe App eingebunden werden.
Die Parametrierung wandert damit ohne Zwischenebene vom GitOps ins Monorepo, was nicht ganz best practice ist, aber unnötiges pushen ins GitOps spart.

- Bei App-owned Deployments liegen Kustomize-Base, Overlays und der Image-Build im App-Repo. CI baut das Image, pinnt den immutable Digest im generierten `deploy`-Branch (Force-Push) und ArgoCD trackt genau diesen Branch. Das GitOps-Repo behält nur die ArgoCD-`Application` und clusterweite Konventionen.
- Belegt sind zwei Varianten: `mittag` (privates Gitea-App-Repo, Umstellung von In-Repo-Manifesten auf App-Repo in `d1e5c5d`) und `youtube-cleaner` (öffentliches GitHub-App-Repo, öffentliches GHCR-Image, kein Pull-Secret; `14758a0`, `c136652`, App-Repo `686aafd`).
- Die wichtigsten Stolpersteine liegen weniger im Build als an den Nahtstellen: ArgoCD-Repo-Zugriff (`repo-creds` statt Deploy-Key je Repo), Registry-`imagePullSecrets`/PAT, fehlende Operatoren (kein External Secrets Operator auf `vps25`), Runbook-Hinweise in `spec.info` statt `annotations`, Pod-Hinweise im App-Repo und der absichtlich ungeschützte, generierte `deploy`-Branch.
- Kubernetes-Secrets-Isolation, Machine-User/`repo-creds` und die Abgrenzung zum Secret Manager: siehe LL-014.

## Ausgangslage

- **Vor der Umstellung:** `mittag` lag vollständig im GitOps-Repo (`base/mittag/` plus `overlays/vps25/mittag/`, angelegt in `d30feb2`). Die ArgoCD-Application zeigte auf `overlays/vps25/mittag` im GitOps-Repo, das Deployment nutzte ein mutables `:latest`-Image mit `imagePullPolicy: Always` (`d30feb2:base/mittag/deployment.yaml`).
- **Zielbild:** Das App-Repo besitzt Base, Overlay und CI; ArgoCD bleibt der einzige Schreiber in den Cluster. Das GitOps-Repo hält nur die Application und Konventionen (`README.md`, `SPEC.md`, `doc/gitea-runner.md` Abschnitt „App-owned deployments“, eingeführt mit `d1e5c5d`).
- **Cluster-/Registry-Kontext:** Auf `vps25` laufen k3s und eine Docker-basierte Gitea-Instanz auf demselben Host. Die Gitea-Registry ist privat (Pull über `gitea-pull`-Secret pro Namespace), die YouTube-App liegt dagegen auf GitHub und ihr GHCR-Package ist öffentlich (`doc/discord-matrix-link-cleaner.md`, `argocd/vps25/youtube-cleaner.yaml`).
- **Kein ESO:** External Secrets Operator ist auf `vps25` nicht installiert; in `README.md` steht ein Secrets Manager noch als offener Punkt (`🔲`). Deshalb müssen Secrets außerhalb von Git manuell angelegt werden.

## Was wir gebaut/gemacht haben

### 1. `mittag`: Umstellung auf App-owned Deployment

- `d30feb2` legte die App noch als Manifeste im GitOps-Repo an; `d1e5c5d` löschte `base/mittag/` und `overlays/vps25/mittag/` und stellte die Application auf das separate App-Repo mit `targetRevision: deploy` und `path: deploy/overlays/vps25` um.
- Das App-Repo hält Beispielwerte; instanzspezifische Werte werden in der GitOps-Application per Inline-Kustomize-Patch gesetzt (`argocd/vps25/mittag.yaml`):
  - Ingress-Host und öffentliche URL (`GUMPERT_PUBLIC_URL`) werden als Patches überschrieben, statt Manifeste zu kopieren.
  - `e4c44cf` ergänzte den Edge-/Ingress-Patch für Docker-Traefik; `efa1358`, `502d39b` und `d2b6e27` änderten Host/URL im Application-Patch.
- **CI-Vertrag** (`doc/gitea-runner.md`, `d1e5c5d`): Image bauen und pushen → immutable Digest im Overlay pinnen → `deploy`-Branch force-pushen. Der Branch darf weder geschützt noch von Hand editiert werden; im synchronisierten Overlay darf kein mutabler Tag stehen.
- **Getrennte CI-Jobs:** Im App-Repo `mittag` sind `build` (nur `contents: read`, Registry-PAT für den Push) und `deploy` (nur `contents: write`, kein Registry-Token) getrennte Jobs (`63beb83`); der Digest wird über `needs.build.outputs.digest` übergeben. `4112406` ergänzte einen Provenance-Kommentar (Zeitpunkt, Commit, Branch/Tag) am gepinnten Digest. Die Trennung lief in der Session 2026-12-13/14; ein formales Testprotokoll in `doc/feature-tests.md` fehlt. Fehlt die Actions-Token-Berechtigung `contents: write`, schlägt der CI-Push mit `403` fehl; als Workaround ist in den Betriebsnotizen ein PAT als Secret dokumentiert.

### 2. `youtube-cleaner`: App-owned aus einem öffentlichen GitHub-Repo

- `14758a0` fügte `argocd/vps25/youtube-cleaner.yaml` und `doc/discord-matrix-link-cleaner.md` hinzu. Die App liegt in einem öffentlichen GitHub-Repo; ArgoCD liest `targetRevision: deploy`, `path: gitops/apps/youtube-cleaner`.
- Kein `imagePullSecret`, weil das GHCR-Package öffentlich ist. Es gibt laut Runbook keinen Service, Ingress oder PVC; Probes laufen gegen den pod-lokalen Health-Endpoint auf Port `8080`.
- **Fehlender ESO wird mit Kustomize-Delete-Patch umgangen:** Das Upstream-Manifest enthält ein `ExternalSecret` (`external-secrets.io/v1`). Die Application entfernt diese Ressource mit einem Kustomize-Patch (`$patch: delete`) und dokumentiert stattdessen die manuelle Erstellung des flachen Secrets `youtube-cleaner-secrets` im Namespace `youtube-cleaner`. Fehlt das Secret, bleibt der Pod in `CreateContainerConfigError`. Weil das Secret nicht von ArgoCD verwaltet wird, löscht ein Prune der Application es nicht.
- Instanzwerte (u. a. Discord aktiv, Matrix deaktiviert) werden per Kustomize-Patch in die Upstream-`ConfigMap` `youtube-cleaner-config` geschrieben. Änderungen an Secret/ConfigMap erfordern laut Runbook ein `rollout restart`; Image-Updates laufen automatisch über den neuen Digest im `deploy`-Branch.
- **Runbook-Hinweise verschoben:** `14758a0` startete mit `metadata.annotations.secrets`; `c136652` verlagerte die `kubectl`-Hinweise in `spec.info` der Application (und ergänzte einen Hinweis in `argocd/root.vps25.yaml`), weil ArgoCD Annotationen als einen unleserlichen Block inklusive Tracking-/Last-Applied-Annotationen rendert. Der Upstream-Pod trägt den kurzen Hinweis `example.com/required-secrets: youtube-cleaner-secrets` und konkrete `kubectl`-Beispiele als Kommentare; beides gehört ins App-Repo (siehe Nachtrag „Pod-Hinweise im Quellprojekt“). Der `deploy`-Branch wird aus `main` generiert, deshalb erreichen die Pod-Hinweise den Cluster erst nach Push und erfolgreichem CI-Lauf.

### 3. ArgoCD-Zugriff und Registry-Secrets

- **Erst Deploy-Key pro Repo:** `1ec4c77` beschrieb in `argocd/vps25/mittag.yaml` ein `repository`-Secret (`argocd.argoproj.io/secret-type=repository`) mit Read-only-Deploy-Key für das App-Repo.
- **Dann konsolidiert:** `e3ab8c4` stellte auf einen dedizierten Gitea-Machine-User um: ein SSH-Key, registriert als `repo-creds`-Secret mit URL-Präfix (`argocd.argoproj.io/secret-type=repo-creds`, `type=git`) statt Deploy-Key je Repo. Der private Key bleibt außerhalb von Git; danach `argocd-repo-server` neu starten. `doc/gitea-runner.md` nennt seitdem beide Varianten (Read-only-Deploy-Key oder Machine-User mit `repo-creds`).
- **Registry-Pull-Secret** (`1a5fb01`, `doc/gitea-runner.md` Abschnitt „Registry imagePullSecret“): user-weiter Gitea-PAT mit Scope `read:package`, Kubernetes-Secret `gitea-pull` vom Typ `docker-registry` pro Namespace, referenziert per `imagePullSecrets` im Deployment. Der `--docker-server` muss exakt zum Image-Host passen. CI-Push-Token nicht für Pulls wiederverwenden; für getrennte Revocation ein Read-only-Token pro Cluster.
- **Keine Secret-Werte in Metadaten:** Labels/Annotationen dürfen nur Hinweise enthalten; es gibt keinen Kubernetes-Standard für „required secrets“. Verbindlich sind `imagePullSecrets` plus das tatsächlich existierende Secret.

## Was schiefging / Erkenntnisse

- **Fehlende ArgoCD-Credentials sehen wie ein Branch-Problem aus:** Ohne passendes Credential meldet ArgoCD `revision deploy must be resolved` bzw. `SSH_AUTH_SOCK not-specified` (`argocd/vps25/mittag.yaml`, Troubleshooting-Notizen). Häufigste Ursachen laut Notizen: `repo-creds` fehlt/falsch gelabelt, URL-Präfix passt nicht zur `repoURL`, Key gehört nicht zum Machine-User oder User hat keinen Lesezugriff, Secret nach dem letzten `repo-server`-Start angelegt. Ein `repo-creds`-Präfix deckt mehrere Repos ab, ist aber auch weiter gefasst als ein Repo-Deploy-Key (Least-Privilege-Frage).
- **Kein ESO, kein GitOps für Secrets:** Der Delete-Patch ist eine bewusste, cluster-spezifische Ausnahme. Ohne Delete-Patch scheitert der Sync mit `no matches for kind "ExternalSecret"`. Das manuelle Secret liegt außerhalb von ArgoCD; Rotation, Backup und Wiederherstellung sind nicht automatisiert. Der fehlende Patch wäre ein Sync-Fehler, kein Fallback.
- **Annotations sind kein gutes Runbook-UI:** Der Wechsel von `annotations.secrets` zu `spec.info` (`c136652`) macht Hinweise in der ArgoCD-UI lesbar. Konsequenz: Beide Apps nutzen unterschiedliche Muster (`mittag` noch `annotations.secrets`, `youtube-cleaner` `spec.info`) – ein Standard fehlt noch.
- **`deploy`-Branch ist absichtlich ungeschützt:** CI force-pusht; Branch-Schutz oder manuelle Commits brechen den Workflow. Dadurch gehen Hand-Edits verloren, und es gibt keine Branch-Historie/Audit-Spur im üblichen Sinn. Rollback und Nachvollziehbarkeit hängen am App-Repo/CI; ein dokumentierter Rollback- oder Schutzmechanismus (z. B. Tag/History) fehlt in den vorhandenen Dateien.
- **Berechtigungen des CI-Tokens:** Laut Betriebsnotizen braucht der `deploy`-Job `contents: write`; sonst `403`. Die Trennung `build` (Push-Token) vs. `deploy` (Schreibrecht auf Git, kein Registry-Token) ist eine sinnvolle Minimierung, steht aber nicht in der öffentlichen Doku.
- **Registry-Host muss exakt passen:** Das Pull-Secret ist namespace-gebunden und host-spezifisch; ein falscher `--docker-server` führt zu `ImagePullBackOff`. Für das öffentliche GHCR-Image von `youtube-cleaner` ist gar kein Pull-Secret nötig – nicht vorsorglich eines anlegen.
- **Inline-Patches erzeugen Drift-Risiko:** Die Application enthält instanzspezifische Werte (Host, `GUMPERT_PUBLIC_URL`, `GUMPERT_VAPID_SUBJECT`) und gewinnt gegenüber dem App-Repo. Die Beispielwerte im App-Repo dürfen nicht als echte Umgebungswerte missverstanden werden; Kommentare und Patch-Liste müssen bei Änderungen mitgepflegt werden.
- **Pfadkonventionen sind nur teilweise einheitlich:** Gemeinsam sind Branch `deploy` und Digest-Pinning; die Pfade unterscheiden sich (`deploy/overlays/vps25` bei `mittag`, `gitops/apps/youtube-cleaner` bei `youtube-cleaner`). Die SPEC beschreibt `deploy/` im App-Repo als generisches Muster.

## Nachtrag 2026-12-15 – Beispielwerte im App-Repo, Overrides in GitOps

- **Entscheidung:** Das App-Repo behält seine Beispielmanifeste und den
  generierten `deploy`-Branch mit Image-Digest. Die echte Domain und die
  wenigen öffentlichen Env-Werte werden ausschließlich im
  GitOps-Application-Objekt (`argocd/vps25/mittag.yaml`) als Inline-
  Kustomize-Patches gesetzt. Der `deploy`-Branch enthält keine echten
  Umgebungswerte.
- **Warum:** Für zwei bis drei Overrides ist das die kleinste Lösung ohne
  Cross-Repo-CI-Schreibzugriff, ohne Helm und ohne kopierte Manifeste. Das
  App-Owned-Muster bleibt erhalten.
- **Grenze:** Das ist nicht die vollständige Config-Repo-Trennung, die Argo CD
  für größere Setups empfiehlt. Bei vielen Umgebungen oder mehr als einer
  Handvoll Overrides wären Helm-Values oder ein zentrales Config-Repo sauberer.
- **Root/Child:** Die Root-App heißt `root-vps25`, die Mittag-App `mittag`.
  Für eine Migration müssen beide pausiert werden, weil die Root-App die
  Sync-Policy der Child-App per `selfHeal` zurücksetzen kann.
- Quelle: Betriebsnotizen zur Edge-/Migrationssession (2026-12-15).

## Nachtrag 2026-12-15 – Pod-Hinweise im Quellprojekt

- **Entscheidung:** ArgoCD-Runbook-Hinweise bleiben in `spec.info` der
  Application. Der kurze Pod-Hinweis und die konkreten `kubectl`-Beispiele
  gehören ins App-Repo, nicht in einen Kustomize-Patch des GitOps-Repos.
- **Warum:** Das Pod-Template und die Secret-Abhängigkeit
  (`envFrom.secretRef`) gehören dem App-Repo. Ein Patch im GitOps-Repo würde
  dieselbe Stelle von außen überschreiben, wäre nur für diesen Cluster
  sichtbar und würde bei Upstream-Änderungen driften.
- **Umsetzung:** `gitops/apps/youtube-cleaner/deployment.yaml` trägt am
  Pod-Template `example.com/required-secrets: youtube-cleaner-secrets` und am
  `secretRef` konkrete `kubectl`-Beispiele (Discord-only und Discord+Matrix,
  `<namespace>`-Platzhalter, Restart). Die README verweist darauf.
  App-Repo-Commit `686aafd`.
- **Grenze:** YAML-Kommentare sind kein ArgoCD-UI; die sichtbaren Befehle
  stehen in `spec.info`. Der `deploy`-Branch ist ein CI-Artefakt; die
  Pod-Hinweise erreichen den Cluster erst nach Push auf `main` und
  erfolgreichem CI-Lauf. `github/deploy` stand am 2026-12-15 noch auf
  `1f013fa` (Digest von `e8b56aa`), also vor `686aafd`; ein Live-Nachweis
  fehlt.
- **Quelle:** App-Repo und Betriebsnotizen (2026-12-15).

## Nachtrag 2026-12-19 – SBOM/Provenance im App-owned CI-Template

- **App-owned CI-Template (Gitea) setzt seit 2026-12-18 `provenance: mode=max` + `sbom: true`**
  im Build-Step; das GitHub-Template hat beides für Nicht-PR-Pushes bereits. Für App-Repos,
  die vorher kopiert wurden (z. B. DWE), müssen die zwei Zeilen ins App-Repo nachgezogen
  werden. Der Build-/Deploy-Vertrag ändert sich nicht: `build` pusht, der `deploy`-Job pinnt
  weiter den von `build-push-action` gelieferten Digest im `deploy`-Branch.
- **Registry-/Digest-Wirkung:** Die Attestation-Manifeste liegen im Image-Index in derselben
  Registry; Pull-Secrets/Manifeste bleiben unverändert. Der Tag löst auf einen Index mit
  `linux/amd64`-Manifest plus `unknown/unknown`-Attestation-Manifest auf (nicht als Plattform
  interpretieren; der Index-Digest wird gepinnt, der Plattform-Digest ist Attestation-Subject).
- **Grenzen:** Attestations sind unsigniert; `mode=max` legt Build-Args offen (keine Secrets
  als Build-Args). Die Gitea-Registry muss Attestation-Manifeste akzeptieren; vorab per
  Test-Push prüfen. Details/Befunde in LL-015 und `templates/SBOM-WORKFLOW-PROPOSAL.md`.

## Evidenz (Commits/Dateien)

- **Dateien:** `argocd/vps25/mittag.yaml`, `argocd/vps25/youtube-cleaner.yaml`, `argocd/root.vps25.yaml`, `doc/discord-matrix-link-cleaner.md`, `doc/gitea-runner.md`, `README.md`, `SPEC.md`; ergänzend nicht-öffentliche Betriebsnotizen.
- **Commits:**
  - `d30feb2` – erste In-Repo-Manifeste für `mittag` (noch `:latest`).
  - `d1e5c5d` – Umstellung auf App-Repo/`deploy`-Branch, Doku-Abschnitt „App-owned deployments“.
  - `1ec4c77` – Deploy-Key-Hinweis in `annotations.secrets`.
  - `e3ab8c4` – Konsolidierung auf Machine-User + `repo-creds`-URL-Präfix.
  - `1a5fb01` – `imagePullSecrets`/PAT-Dokumentation.
  - `14758a0`, `c136652` – `youtube-cleaner`-Application, Runbook, Delete-Patch und `spec.info`; kein Pod-Patch im GitOps-Repo.
  - `e4c44cf`, `efa1358`, `502d39b`, `d2b6e27` – Änderungen an den Inline-Patches der `mittag`-Application.
  - App-Repo `mittag` (extern): `6c78ef4` – Manifeste/CI im App-Repo; `63beb83` – getrennte `build`-/`deploy`-Jobs; `4112406` – Provenance-Kommentar am Digest; `5701f96`, `a806b0f` – Host-Ingress/Root-Path.
  - App-Repo `discord-matrix-link-cleaner` (extern): `686aafd` – Pod-Hinweis `example.com/required-secrets` und konkrete `kubectl`-Beispiele im Deployment/README. Der `deploy`-Branch `1f013fa` (Stand 2026-12-15) enthält diesen Commit noch nicht.

## Öffentliche Evidenz (GitHub)

Seit Commit `6bc5da7` (2026-12-15) sind die zugehörigen Manifeste und Doku im öffentlichen Export enthalten:
- `argocd/vps25/mittag.yaml`, `argocd/vps25/youtube-cleaner.yaml`, `argocd/root.vps25.yaml`
- `doc/discord-matrix-link-cleaner.md`, `doc/gitea-runner.md`

Die oben genannten Commit-Hashes (`d30feb2`, `e3ab8c4`, …) sind Herkunftsnachweise aus der nicht-öffentlichen Entwicklungshistorie; die öffentliche Evidenz sind die Dateien im öffentlichen Repo seit `6bc5da7`.

## Offene Fragen / noch zu verifizieren

- **Live-Nachweis:** Im Repo gibt es kein Testprotokoll/Feature-Test-Ergebnis, das einen erfolgreichen End-to-End-Sync und Rollout von `mittag` oder `youtube-cleaner` belegt (`doc/feature-tests.md` enthält keine Treffer zu beiden Apps). Betriebsnotizen beschreiben Reihenfolge und erwartete Zustände, aber keinen abschließenden Nachweis.
- **Welche Credential-Strategie ist Standard?** `doc/gitea-runner.md` erlaubt weiterhin Deploy-Key *oder* Machine-User-`repo-creds`; `e3ab8c4` nutzt Letzteres. Least-Privilege, Rotation und Revocation sind zu klären.
- **Umgang mit `deploy`-Branch:** Soll es zusätzlich Tags/Release-Historie, einen dokumentierten Rollback oder eine Schutzmaßnahme gegen versehentliche Hand-Edits geben? Wie wird ein fehlgeschlagener CI-Lauf sichtbar?
- **Secrets-Management:** Wann kommt External Secrets/Sealed Secrets statt manueller Secrets und Kustomize-Delete-Patch? Sollen bestätigte Secrets (`youtube-cleaner-secrets`, `gitea-pull`) dokumentiert/gebackupt werden?
- **Runbook-Standard:** Für `youtube-cleaner` entschieden: `spec.info` für die ArgoCD-UI, kurzer Pod-Hinweis und `kubectl`-Beispiele im App-Repo (`686aafd`). `mittag` nutzt weiterhin `annotations.secrets`; Vereinheitlichung und Bereinigung veralteter Kommentare (z. B. „two public env values“ in `mittag.yaml`) stehen aus.
- **CI-Realität:** Die Aufteilung in `build`/`deploy`-Jobs ist im App-Repo `mittag` umgesetzt (`63beb83`, `4112406`), liegt aber außerhalb dieses Repos; ein formales Testprotokoll fehlt. Der `403`-Workaround steht in den Betriebsnotizen.
- **Pfadkonvention:** Soll `gitops/apps/...` oder `deploy/...` der Standard im App-Repo sein? `SPEC.md` nennt `deploy/`.

## Interview-/Explain-back-Fragen

1. Warum wandert das Overlay ins App-Repo, und was bleibt im GitOps-Repo? Wer schreibt am Ende in den Cluster?
2. Was passiert genau, wenn der `deploy`-Branch force-gepusht wird – und warum darf er nicht geschützt werden?
3. Wie unterscheiden sich `repository`-Secret und `repo-creds`-Secret in ArgoCD? Welche Fehlermeldung sieht man, wenn das Credential fehlt?
4. Warum braucht `mittag` ein `gitea-pull`-Secret, `youtube-cleaner` aber nicht? Warum reicht ein CI-Push-Token nicht für Pulls?
5. Wie wird ein Upstream-`ExternalSecret` auf einem Cluster ohne ESO behandelt – und welche Nebenwirkungen hat dieser Workaround?
6. Warum stehen Runbook-Befehle in `spec.info` statt in `annotations`? Warum gehören der Pod-Hinweis und die `kubectl`-Beispiele ins App-Repo statt in einen Kustomize-Patch der Application? Und warum ist `example.com/required-secrets` kein Ersatz für das Secret?
