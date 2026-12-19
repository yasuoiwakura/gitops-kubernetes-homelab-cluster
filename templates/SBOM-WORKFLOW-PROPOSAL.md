# Vorschlag: SBOM- und Attestation-Workflows in den Build-Templates

Stand: 2026-12-18 · Status: **V0 im Gitea-Template umgesetzt**; V1–V4 noch
Vorschlag · Begründung/Hintergrund:
[`doc/lessons/LL-015-sbom-attestations-image-inventar.md`](../doc/lessons/LL-015-sbom-attestations-image-inventar.md) ·
DWE-Übergabe: `docker-watch-exploits/docs/06-sbom-attestations-handoff.md`

## 0. Ausgangslage

| Datei | Ist-Stand (2026-12-18) |
|---|---|
| `templates/deploy-branch/github/.github/workflows/build-deploy.yml` | `provenance: mode=max` und `sbom: true` für Nicht-PR-Pushes sind gesetzt (BuildKit-Attestations, **unsigniert**). Keine SBOM-Kopie im Image, keine GitHub Artifact Attestation (`actions/attest`), keine CycloneDX-Attestation. Public GitHub/GHCR, Actions per SHA gepinnt. |
| `templates/deploy-branch/gitea/.gitea/workflows/build-deploy.yml` | `docker/build-push-action@v6`; **V0 umgesetzt (2026-12-18):** `provenance: mode=max` + `sbom: true` gesetzt. Remote-BuildKit (`moby/buildkit:v0.34.2` im Cluster), Job-Pods unprivilegiert, kein Docker-Daemon, keine Docker-Actions/`docker://`-Steps. Push über Plain-HTTP-Endpunkt, Pull über TLS-Host; Registry-Referrers-API nicht verlässlich belegt. |
| App-Repos mit Gitea-Template (z. B. DWE) | kopierter Stand vor V0, noch kein `sbom`/`provenance`; beim nächsten Template-Abgleich die zwei Zeilen übernehmen. |

**Ziel:** Wenig Aufwand, hoher Nutzen. Die SBOM-Kopie im Image ist ausdrücklich
gewünscht (Resilienz bei Registry-Ausfall/unabhängig von Authentizität).
Sie löst aber ein anderes Problem als signierte Attestations: **Verfügbarkeit
vs. Vertrauen**. Der Vorschlag trennt beides und kombiniert sie.

## 1. Bewertungsmaßstab

- **Komplexität:** `+1` = 1–3 Zeilen, keine neuen Secrets; `+2` = ein
  zusätzlicher Step/Tool/Permission; `+3` = mehrere Steps, Temp-Build,
  Digest-Wechsel oder Key-Management.
- **CI-Verzögerung:** Schätzungen für typische kleine App-Images (10–200 MB),
  **nicht gemessen**; im Test-Repo mit `time` prüfen (BuildKit-Scan, Wrapper-
  Build/Push, Tool-Download).
- **DWE-Nutzung:** `einfach` = lokale Datei über bestehendes `create`+Archiv;
  `mittel` = Registry-Manifest/Referrer + Auth; `schwer` = Signaturprüfung/
  Tooling.
- **Seriosität:** 0–100 (geschätzt): Widerstand gegen nachträgliche
  Veränderung + Verifizierbarkeit durch Dritte. Eingebettete Kopie ist
  selbst behauptet; signierte Attestation mit geprüfter Identity ist hoch.
- **Standard-Tool-Nutzen in %:** **geschätzter Anteil** der Ziel-Workflows
  gängiger Tools, die die Information ohne eigene Zusatzarbeit direkt
  verwerten können (0–100 % je Tool). Keine Messung; Definition:
  - **Trivy:** `--sbom-sources oci` bzw. SBOM-Erkennung im Image/SBOM-Scan
  - **Grype/Syft:** automatische Scan-Eingabe oder SBOM-Extraktion
  - **Docker Scout:** liest Attestation/Index selbst
  - **Dependency-Track:** direkter Upload/Import ohne Extraktion
  - **Policy/Admission (Kyverno/Sigstore):** Verifikation/Erzwingung
  - **Offline/Mirror/`docker save`:** Informationserhalt ohne Registry

## 1a. Messung 2026-12-18 (lokal, nicht Cluster-CI)

Umgebung: Docker Desktop 29.10.1, BuildKit **v0.35.1** (Cluster: v0.34.2),
buildx v0.39.0, lokale Registry (`registry:2` auf localhost), Test-Image =
DWE-Image (`python:3.12-slim` + FastAPI/uvicorn/httpx/PyYAML/pydantic, 116
Pakete: 87 deb, 21 pypi, 8 ohne/ generisch). Jeweils Warm-Build mit
gecachten Basis-Layern (entspricht CI-Folge-Build mit geändertem App-Layer).

| Messung | Ergebnis |
|---|---|
| V0: Warm-Build ohne Attestation (`push`) | 1,71–1,83 s |
| V0: Warm-Build `--sbom=true --provenance=mode=max` | 2,26–2,29 s (SBOM-Scan-Step gecacht; **+0,5 s**) |
| V0: ungecachter SBOM-Scan-Step (Log) | **~1,3 s** (Syft-Scanner v1.13.0) |
| V0: erstmaliger Pull des Scanner-Images (52 MB, Log) | **~2,9 s** (einmalig, danach BuildKit-Cache) |
| V1: SPDX aus Attestation extrahieren (`buildx imagetools inspect --format '{{ json .SBOM.SPDX }}'`) | **1,9–2,8 s**, 2,25 MB UTF-8 (2.705 Files, 116 Pakete, 3.536 Relationships) |
| V1: Wrapper-Build+Push **ohne** `sbom`/`provenance` | 1,59–2,38 s |
| V1: Wrapper-Build+Push **mit** `sbom: true` + `provenance: mode=max` | 3,81–4,27 s (zweiter Scan ~+2,2 s) |
| V1: neue SBOM-Schicht (gzip) | **250 KB** (Layer `sha256:9cfbc3b3…`; Basis-Blobs nicht neu gepusht) |
| V1: eingebettete Datei lesen (`docker create` + `docker cp`, DWE-Weg) | **0,53 s** |
| V1: Pull des Wrapper-Images lokal | 1,53 s |

**Zwei wichtige Befunde aus der Messung:**
1. **V1 ist viel billiger als geschätzt:** statt „+10–40 s“ sind es lokal
   **~4–8 s** insgesamt (Extraktion ~2 s + Wrapper-Build ~1,6–4,2 s). Der
   Großteil der ursprünglichen Schätzung war konservativer Puffer für
   Tool-Downloads/Trivy-DB/Netz; BuildKit-Syft braucht keinen DB-Download,
   die Basis-Layer sind im BuildKit-Cache und der Wrapper pusht nur eine
   kleine Schicht.
2. **SBOM im Image + zweiter `--sbom=true`-Scan dupliziert Pakete:** Das
   Wrapper-Image mit `/usr/share/sbom/image.spdx.json` ergab im zweiten
   BuildKit-SBOM **231 statt 116 Pakete** (jedes Paket doppelt: einmal aus
   Paket-DB, einmal aus der eingebetteten SBOM). Ein Dateiname ohne
   erkannte Endung (Test: `/usr/share/sbom/image.json`) ergab 116 Pakete,
   `.spdx`/`.sbom`/`.spdx.json` wurden vom Syft-SBOM-Cataloger erkannt.
   → Der finale Wrapper-Build sollte **nicht** erneut `sbom: true` scannen;
   stattdessen die SBOM vom Basis-Build an den finalen Digest attestieren
   (GitHub: `actions/attest`; Gitea: cosign/Referrer-Helper oder bewusst
   ohne finale Attestation, dann lebt nur die eingebettete Kopie).

## 2. Bausteine

### V0 – BuildKit SBOM + Provenance im Gitea-Template nachziehen (P0, umgesetzt)

GitHub hatte es bereits; im Gitea-Template ist es am 2026-12-18 eingebaut
(DWE-App-Workflow als kopiertes Template noch offen). Änderung in
`docker/build-push-action` (Gitea `@v6`):

```yaml
      - name: Build and push
        id: image
        uses: docker/build-push-action@v6
        with:
          context: .
          push: true
          tags: ${{ steps.meta.outputs.tags }}
          provenance: mode=max
          sbom: true
```

**Vorab testen:** Akzeptiert die Gitea-Registry den Image-Index mit
Attestation-Manifest (`platform: unknown/unknown`,
`application/vnd.docker.attestation.manifest.v1+json`)? Falls nein:
`provenance: false`/`sbom: false` und nur V1 (eingebettete Kopie) oder
Registry-Update abwarten.

| Dimension | Bewertung |
|---|---|
| Komplexität | **+1** (2 Zeilen, keine Secrets/Permissions) |
| CI-Verzögerung | **gemessen lokal:** +0,5 s bei gecachtem Scan-Step, ~+1,3 s ungecachter Scan, einmalig ~+2,9 s Scanner-Image-Pull (52 MB). Cluster-CI (v0.34.2) nicht gemessen, Größenordnung ähnlich; erster Build ggf. +3–5 s. |
| DWE-Nutzung | **mittel**: BuildKit-Attestation-Manifest im Image-Index per Digest lesen (kein Referrers-API nötig); kein File im Image |
| Seriosität | **ca. 50/100**: Provenance `mode=max` + SBOM an Digest gebunden, aber unsigniert; Vertrauen nur über kontrollierten Registry-Schreibzugriff |
| Standard-Tool-Nutzen | Docker Scout 95 %, Trivy 40 %, Grype/Syft 45 %, Dependency-Track 65 %, Policy 25 %, Offline 25 % → Ø ca. **45 %** |
| Private/GitHub | GitHub: bereits vorhanden. Gitea: höchster Nutzen pro Aufwand; private Registry mit Token-Schreibschutz macht unsignierte Attestation intern brauchbar. **Fast No-Brainer:** vorher nur testen, dass die Gitea-Registry den Attestation-Index akzeptiert; `mode=max` legt Build-Args offen (keine Secrets als Build-Arg). |

### V1 – SBOM-Kopie im Image via Append-/Wrapper-Layer (P1, beide Templates)

Erfüllt den Wunsch „SBOM im Image“ **ohne Dockerfile-Änderung in jedem App-Repo**.

**Ablauf (nur bei Push, nicht bei PR):**
1. Build & Push wie bisher mit `sbom: true`/`provenance: mode=max` → Digest `D1`.
2. SPDX aus der Registry-Attestation extrahieren und validieren:
   ```bash
   # Single-Platform (aktuell linux/amd64); bei Multi-Platform via (index .SBOM "linux/amd64").SPDX
   docker buildx imagetools inspect "$IMAGE@$D1" \
     --format '{{ json .SBOM.SPDX }}' > sbom.spdx.json
   ```
   JSON-Validierung (Python ist im Job vorhanden): `spdxVersion` und
   `packages` müssen vorhanden sein, sonst Job abbrechen (keine leere
   Kopie einbetten). Bei Multi-Platform/`.SBOM`-Map robust parsen
   (`SPDX` direkt oder unter Plattform-Key).
3. Temp-Kontext `.sbom-append/` bauen:
   ```dockerfile
   ARG BASE
   FROM ${BASE}
   COPY sbom.spdx.json /usr/share/sbom/image.spdx.json
   ```
   mit `BASE=$IMAGE@$D1`, denselben Tags wie Schritt 1, `push: true`.
   **Wichtig (Messbefund):** Wrapper-Build **ohne** `sbom: true` (nur
   `push: true`, optional `provenance: mode=max`), sonst dupliziert der
   zweite Syft-Scan die Pakete aus der eingebetteten SBOM (116 → 231). Die
   SBOM vom Basis-Build wird stattdessen an den **neuen** Digest `D2`
   attestiert: auf GitHub per `actions/attest` (V2, `sbom-path=sbom.spdx.json`,
   `subject-digest=D2`); auf Gitea optional per cosign/Referrer-Helper oder
   man akzeptiert, dass nur die eingebettete Kopie am finalen Digest hängt
   (V0-Attestation bleibt am Basis-Digest `D1`). Alternativ-Workaround:
   Dateiname ohne erkannte Endung (Test: `/usr/share/sbom/image.json`)
   verhindert die Duplikate, kostet aber Trivys Auto-Erkennung im Image.
4. Job-Output auf `D2` umstellen (Deploy-Branch pinnt `D2`); Temp-Verzeichnis
   löschen. Bei PR-Builds (GitHub) Wrapper überspringen und alten Output
   behalten.

**Warum Wrapper statt Dockerfile-`COPY`?** Die Templates liefern keine
Dockerfiles; ein Wrapper funktioniert für jedes App-Repo, erbt Labels/User/
Entrypoint der Basis und pusht nur eine neue kleine Schicht (Basis-Blobs
werden per Digest dedupliziert). Alternative für App-Repos, die ihr
Dockerfile anfassen dürfen: CI erzeugt vor dem Build eine Source-SBOM und das
Dockerfile macht `COPY sbom.cdx.json /usr/share/sbom/` (billiger, aber nur
Source-Inventar, keine OS-Pakete aus dem Rootfs).

| Dimension | Bewertung |
|---|---|
| Komplexität | **+3**: Extract + Validierung + Wrapper-Build + Digest-Wechsel (~40–80 Zeilen YAML/Helper, neue Fehlerfälle, PR-Conditional) |
| CI-Verzögerung | **gemessen lokal ~4–8 s** (Extraktion 1,9–2,8 s + Wrapper-Build/Push 1,6–2,4 s ohne bzw. 3,8–4,3 s mit zweitem Scan; ohne zweiten Scan ~+3,5–5 s). Cluster-CI nicht gemessen; Netz/CPU können +2–5 s drauflegen. Der große Aufwand ist nicht Rechenzeit, sondern die zusätzliche Workflow-Logik (Digest-Handoff, Extraktions-Fallback bei Plain-HTTP). |
| DWE-Nutzung | **einfach**: feste Datei `/usr/share/sbom/image.spdx.json` über bestehendes `create`+`get_archive`/`read_tar_member` lesen (lokal gemessen 0,53 s); keine Registry/Auth nötig; funktioniert bei Registry-Ausfall, Mirror ohne Referrer, `docker save`. **Größenlimit:** Default 2 MB reicht nicht (gemessen 2,25 MB SPDX bei 116 Paketen inkl. 2.705 Files) → auf z. B. 16 MB anheben/streamen. |
| Seriosität | **allein ca. 15/100**: selbst behauptet, veränderbar, Self-Reference (Kopie beschreibt Image vor dem Anhängen); kein Vertrauensbeweis. Zusammen mit V0/V2 nur Komfort-/Resilienzkopie, Signatur bleibt der Beweis. |
| Standard-Tool-Nutzen | Trivy 80 % (findet `.spdx.json` im Image automatisch), Grype/Syft 35 %, Docker Scout 40 %, Dependency-Track 40 %, Policy 10 %, Offline/Mirror 95 % → Ø ca. **50 %** |
| Image-Größe | **gemessen +250 KB** gzip-Schicht (SPDX 2,25 MB, 116 Pakete/2.705 Files); bei größeren Images entsprechend mehr |
| Private/GitHub | identisch; im privaten Gitea/CR besonders wertvoll (schwächere Referrer-/Signatur-Story), bei GHCR zusätzlich zu V2 sinnvoll für Mirror/Offline. **Vorab testen:** `imagetools inspect` gegen Plain-HTTP-Push-Host (ggf. über BuildKit-Builder oder TLS-Pull-Host mit Auth); falls nicht möglich, Extract per gepinntem Syft-Binary/Registry-API. **Zweiter Scan/Duplikate:** siehe Messbefund; Wrapper ohne `sbom` bauen und SBOM an `D2` separat attestieren. |

### V2 – Signierte SBOM-Attestation auf GitHub (P1b, public; privat nur Enterprise Cloud)

Template-Ziel laut README ist „Public GitHub + GHCR“. Dort ist der Aufwand
klein, der Seriositätsgewinn groß. Nach dem Build (und nach der
SPDX-Extraktion aus V0/V1):

```yaml
    permissions:
      contents: read
      packages: write
      id-token: write          # OIDC für Sigstore
      attestations: write      # GitHub Attestation Store
      artifact-metadata: write # optional für Storage-Record
    steps:
      # ... build/push, digest, sbom.spdx.json extrahieren ...
      - name: Attest SBOM
        uses: actions/attest@<gepinnter SHA>   # v4
        if: github.event_name != 'pull_request'
        with:
          subject-name: ${{ env.IMAGE }}
          subject-digest: ${{ steps.build.outputs.digest }}
          sbom-path: sbom.spdx.json
          push-to-registry: true
```

- `actions/attest` akzeptiert SPDX oder CycloneDX JSON (max. 16 MB), signiert
  per Sigstore (public: Public Good + Transparenzlog; private: GitHub-Instanz
  ohne öffentliches Log) und legt die Attestation im GitHub-Store und per
  `push-to-registry` als Referrer in GHCR ab. Verifikation:
  `gh attestation verify oci://<image>@<digest> --owner ... --predicate-type ...`.
- **Mit V1 koppeln:** `subject-digest` muss der **finale** Digest `D2` des
  Wrapper-Images sein (nicht `D1` des Basis-Builds); die SPDX-Datei aus dem
  Basis-Build beschreibt pakettechnisch dasselbe Image (nur die zusätzliche
  SBOM-Datei fehlt im Self-Reference, siehe V1). So entfällt der zweite
  BuildKit-Scan und die Duplikat-Falle.
- **Verfügbarkeit:** Public Repos auf allen aktuellen GitHub-Plänen; private/
  interne Repos nur mit **GitHub Enterprise Cloud**. Für private GitHub ohne
  Enterprise: V2 weglassen (V0/V1 bleiben) oder cosign mit Keypair.
- Optional zusätzlich `cosign sign --yes` (keyless, OIDC) für die
  Image-Signatur selbst; `actions/attest` signiert die Attestation, nicht das
  Image-Manifest.

| Dimension | Bewertung |
|---|---|
| Komplexität | **+2** (Permissions + 1 Step; Extraktion aus V1 wiederverwendet; ohne V1 zusätzlicher Extract-Step) |
| CI-Verzögerung | **+5–20 s** geschätzt (Attest-Upload); falls SBOM erst per `anchore/sbom-action` erzeugt wird: +10–60 s |
| DWE-Nutzung | **mittel**: gleiche SPDX-Datei, zusätzlich per gh/cosign verifizierbar; DWE kann `verified=true` + Signer-Identity melden |
| Seriosität | **ca. 95/100** (Sigstore-Signatur, Workflow-Identity, Subject=Digest, öffentliches Transparenzlog) |
| Standard-Tool-Nutzen | Trivy 60 % (Referrer, Verifikation), Grype/Syft 60 % (verify+extract), Docker Scout 70 %, Dependency-Track 70 %, Policy 90 %, Offline 10 % → Ø ca. **60 %** |
| Private/GitHub | Public GitHub: ideal. Private GitHub: nur Enterprise Cloud; Gitea: kein GitHub-Attestation-Store/OIDC-Keyless. Gitea-Äquivalent wäre cosign mit Keypair als Secret (+3 Komplexität, Key-Rotation, +10–25 s) → optional P2. |

### V3 – CycloneDX-Attestation/Referrer für Scanner-/Dependency-Track-Interop (P2, optional)

- Nach dem Build CycloneDX mit Syft (`syft ... -o cyclonedx-json`) oder Trivy
  (`trivy image --format cyclonedx`) erzeugen und per `cosign attest --type
  cyclonedx` bzw. `oras attach`/`trivy referrer put` an den Digest hängen.
  `actions/attest` akzeptiert auch CycloneDX (`sbom-path`).
- **Gitea-Hinweis:** keine Docker-Actions/`docker://`-Steps im Runner; Syft als
  gepinntes Binary mit Checksum installieren oder Node-Action prüfen. Trivy
  lädt beim ersten Lauf die DB (Zeit!); Syft braucht keine DB. Kein
  `curl | sh`.
- Nutzen: Trivy `--sbom-sources oci` erkennt CycloneDX automatisch;
  Dependency-Track nimmt CycloneDX nativ; Grype braucht weiterhin Extraktion.
  DWE kann auch SPDX parsen, braucht V3 nicht zwingend.

| Dimension | Bewertung |
|---|---|
| Komplexität | **+2** (GitHub) / **+3** (Gitea: Binary-Install/Checksum, ggf. cosign) |
| CI-Verzögerung | **+15–60 s** geschätzt (Syft-Download/Install + Scan; Trivy-DB-Download kann kalt deutlich länger sein) |
| DWE-Nutzung | **mittel** (Referrer + CycloneDX-Parser; Verifikation optional) |
| Seriosität | unsigniert ca. 40, signiert ca. 90 |
| Standard-Tool-Nutzen | Trivy 100 %, Grype/Syft 75 %, Docker Scout 65 %, Dependency-Track 95 %, Policy 70 % (signiert), Offline 40 % → Ø ca. **74 %** |
| Private/GitHub | GitHub: einfach via `actions/attest` (CycloneDX) oder `anchore/sbom-action`; Gitea: aufwendiger, nur wenn Trivy-Auto-Discovery/Dependency-Track gebraucht wird. |

### V4 – Source-SBOM + Lockfiles (P2, optional, Ergänzung)

- Python-Lockfile-Standard PEP 751 `pylock.toml` (Final 2025; `uv export`,
  `pip lock` experimentell), Source-SBOM via `cdxgen`/`cyclonedx-py`.
- Liefert Dependency-Graph und „warum“, aber keine Base-OS-Pakete; ersetzt
  V0/V1 nicht. Hilft Compliance/Dependency-Track, kaum DWE-App-Version.

| Dimension | Bewertung |
|---|---|
| Komplexität | **+2** (Tooling + Lockfile-Disziplin im App-Repo) |
| CI-Verzögerung | **+2–20 s** geschätzt (cyclonedx-py schneller, cdxgen langsamer) |
| DWE-Nutzung | **schwer/gering** (~35 %) |
| Seriosität | ca. 10/100 allein |
| Standard-Tool-Nutzen | Trivy 20 %, Grype/Syft 25 %, Docker Scout 10 %, Dependency-Track 85 %, Policy 10 %, Offline 60 % → Ø ca. **35 %** |

## 3. Gesamtvergleich

| Baustein | Templates | Komplexität | CI Δ | DWE | Seriosität | Std-Tools Ø | Empfehlung |
|---|---|---|---|---|---|---|---|
| V0 BuildKit SBOM+Provenance | Gitea (GitHub hat es) | +1 | **gemessen +0,5–4 s** (gecacht/uncached/erster Pull) | mittel | 50 | 45 % | **sofort (Test-Push)** |
| V1 SBOM-Kopie im Image | beide | +3 | **gemessen ~+4–8 s lokal** | **einfach** | 15 (allein) | 50 % | **empfohlen (Wunsch)** |
| V2 GitHub signed attestation | GitHub public | +2 | +5–20 s (geschätzt) | mittel | **95** | 60 % | **empfohlen (GitHub public)** |
| V3 CycloneDX-Referrer | beide (Gitea +3) | +2/+3 | +15–60 s (geschätzt) | mittel | 40/90 | **74 %** | optional, nur bei Bedarf |
| V4 Source-SBOM | App-Repos | +2 | +2–20 s (geschätzt) | gering | 10 | 35 % | optional |

**Kombinationen (geschätzt):**
- **GitHub public: V0 (schon da) + V1 + V2** ≈ Std-Tools Ø **~80 %**,
  DWE einfach (embedded) + verifiziert (V2), Offline/Mirror ~95 %,
  Seriosität ~95 (durch Signatur).
- **Gitea privat: V0 + V1** ≈ Std-Tools Ø **~55–60 %** (Docker Scout/Trivy
  über Index/embedded, Offline 95 %, DWE einfach), Seriosität ~50
  (unsigniert, privates Registry). Optional V3 → Scanner-Interop ~74 %;
  optional cosign-Keypair → Seriosität ~90.

## 4. Empfehlung (Reihenfolge)

1. **V0 jetzt:** `provenance: mode=max` + `sbom: true` ins Gitea-Template
   (und direkt ins DWE-Workflow). Vorher Test-Push gegen Gitea-Registry.
2. **V1 als Default in beide Templates:** eingebettete SPDX-Kopie unter
   `/usr/share/sbom/image.spdx.json` via Append-Layer, **Wrapper ohne
   `sbom`/`provenance`** (Messbefund Duplikate), SBOM per `actions/attest`
   bzw. cosign an den finalen Digest atten. Damit ist die SBOM-Forderung
   (CR-Ausfall/unabhängig von Authentizität) erfüllt; lokal ~+4–8 s.
   Vorher im Gitea-CI verifizieren, wie `sbom.spdx.json` extrahiert wird
   (Plain-HTTP-Registry/`imagetools`); sonst Fallback (Registry-API per
   Python/curl oder gepinntes Syft-Binary).
3. **V2 für das GitHub-Template (public Repos):** `actions/attest` mit
   extrahiertem SPDX + `push-to-registry: true`. Bei privatem GitHub ohne
   Enterprise Cloud nicht aktivieren (Template ist laut README für public
   GitHub gedacht).
4. **Optional:** Gitea-Signierung per cosign-Keypair (eigenes Secret,
   Rotation), V3 CycloneDX nur wenn Trivy-`--sbom-sources oci` oder
   Dependency-Track genutzt werden soll, V4 Source-SBOM für App-Repos mit
   Lockfile-Disziplin.
5. **DWE:** Übergabe `docs/06-sbom-attestations-handoff.md` umsetzen:
   zuerst eingebettete SBOM lesen/berichten, dann Registry-Attestationen mit
   Fallback; Paket-CVEs an Trivy/Grype delegieren.

## 5. Offene Verifikationspunkte vor dem Einbau

- [ ] Gitea-Registry: Push mit `sbom: true`/`provenance: mode=max` (Image-Index
      mit Attestation-Manifest `unknown/unknown`) erfolgreich? Anzeige/Abruf
      in Gitea UI/API?
- [ ] Gitea-Job: `docker buildx imagetools inspect` gegen Plain-HTTP-Push-Host,
      TLS-Pull-Host oder via BuildKit-Builder; Auth-Verhalten; sonst Fallback
      für den SPDX-Extract definieren.
- [ ] Time-Messung für 2–3 echte App-Images in **GitHub/Gitea-Cluster-CI**
      (lokal Docker Desktop v0.35.1 bereits gemessen; Cluster v0.34.2 +
      Netz/CPU offen).
- [ ] Wrapper-Layer: Erbt Labels/User/Entrypoint/Healthcheck? (Erwartung:
      ja via `FROM ${BASE}`); Read-only-Rootfs/non-root: Datei 0644 lesbar?
      (lokal: `docker create`+`cp` 0,53 s, Datei 2,25 MB lesbar).
- [x] Lokal gemessen: BuildKit-Scanner dupliziert Pakete, wenn eingebettete
      SBOM beim zweiten `sbom: true`-Scan im Rootfs liegt (116 → 231);
      Wrapper daher ohne erneuten SBOM-Scan bauen und SBOM an finalen Digest
      attestieren. `/usr/share/sbom/image.json` vermeidet Duplikate, kostet
      aber Trivy-Auto-Erkennung.
- [ ] Verhalten von Trivy/Syft/Docker Scout mit eingebetteter SBOM im Image
      (Duplikate? Nutzung der eingebetteten Datei? Self-Reference?).
- [ ] GitHub: `actions/attest`-Version per SHA pinnen, Permissions minimal,
      Predicate-Type/Verifikation mit `gh attestation verify` prüfen;
      Verhalten bei privatem Repo ohne Enterprise (Job soll nicht rot werden,
      wenn V2 optional ist).
- [ ] SBOM-Größe < 16 MB (GitHub Attest) und < DWE-Dateilimit (2 MB Default
      ggf. anheben/streamen).
- [ ] Keine Secrets in Build-Args (Provenance `mode=max` kann Build-Args
      offenlegen).
