---
id: LL-006
title: vps25-Netzwerk, Docker-Traefik und Edge-Design
status: approved
tags:
  - networking
  - traefik
  - ingress
  - edge
  - vps25
evidence:
  - file: argocd/vps25/traefik-edge-ingressclass.yaml
  - file: argocd/vps25/argocd-ingress.yaml
  - file: argocd/vps25/mittag.yaml
  - file: argocd/root.vps25.yaml
  - file: overlays/vps25/gitea-runner/patches/configmap-env.yaml
  - file: doc/discord-matrix-link-cleaner.md
  - commit: a6d3756
  - commit: b0759fb
  - commit: f8ea3f2
  - commit: 25282a4
  - commit: 47ec5a4
  - commit: e3ab8c4
  - commit: 1a2af4e
  - commit: e4c44cf
  - commit: 14758a0
  - commit: efa1358
  - commit: 502d39b
  - commit: d2b6e27
---

# LL-006 – vps25-Netzwerk, Docker-Traefik und Edge-Design

**Status:** approved

## Kernfrage

Wie baue ich schrittweise und parallel einen Kubernetes Cluster auf einem Produktivsystem auf, ohne den bestehenden Reverse-Proxy zu stören oder Redundanzen aufzubauen?

Nachdem ich sowohl Traefik auf dem Rootserver als auch Caddy im HomeLab auf dezentrale Docker-Labels umgestellt habe, will ich das ganze System nicht gleich wieder komplett ersetzen.

Turns out: Traefik liest neben Docker-Labels auch die Kubernetes-API und ist in heterogenen Systemen absolut zuhause!

## Kurzfassung
- Auf `vps25` laufen ein Docker-Compose-Stack (u. a. Gitea, Docker-Traefik als öffentlicher Edge mit TLS/ACME und Authentik) und k3s auf demselben Host.
- Die erste Kubernetes-Anbindung nutzte hostlose Pfad-Ingresses (`/argocd`, `/mittag`) über den k3s-Traefik hinter Docker-Traefik. Das umging die Anforderung „frei wählbare Domains“ und hatte Sicherheits- und Redirect-Fallstricke.
- Das Edge-Design beschreibt zwei Optionen: **Plan A** (Docker-Traefik als einziger Edge mit nativem Kubernetes-Ingress-Provider über read-only ServiceAccount-Token) und **Plan B** (k3s-Traefik behält TLS, Docker-Traefik macht SNI-Passthrough über eine generierte Host-Liste).
- Umgesetzt bzw. angelegt sind eine getrennte `IngressClass` `traefik-edge`, die ArgoCD-Konfiguration für `/argocd` und ein paralleler Edge-Test für die Mittag-App. Der Commit `1a2af4e` nennt Docker-Traefik „partly working“; ein vollständiger, protokollierter Edge-Test fehlt.
- Zentrale Risiken: öffentlich erreichbare k3s-Traefik-NodePorts und k3s-API, hostlose Ingresses als Catch-all am Edge, doppelte Router-Keys, Host-Header-/Redirect-Probleme sowie ArgoCD-`repo-creds`-Präfixfehler.

## Ausgangslage
- **Docker-Stack:** Docker Compose auf dem Host; Docker-Traefik terminiert TLS, verwaltet ACME-Zertifikate, nutzt Docker-Provider mit Labels und Authentik-/Basic-Auth-Middlewares auf Port 80/443. Gitea läuft darin und ist intern über das Docker-Bridge-Gateway erreichbar (Registry intern HTTP, öffentlich unter separatem Registry-Hostnamen ohne Authentik).
- **k3s auf demselben Host:** k3s-Traefik ist als `LoadBalancer` mit externer Adresse und NodePorts exponiert (8080→32166/TCP, 8443→30405/TCP). Laut Betriebsnotizen (Stand 2026-12-12) waren diese Ports direkt aus dem Internet erreichbar und umgingen damit Docker-Traefik/Authentik. Port 8080 auf der öffentlichen Adresse war k3s-Traefik, nicht ein anderer lokaler Dienst, der nur auf Loopback gebunden ist.
- **ArgoCD** wurde am 2026-12-12 per Bootstrap installiert (Chart `10.11.6`, Namespace `argocd`) und über einen hostfreien Ingress unter `/argocd` erreichbar gemacht; `argocd-server` läuft mit `--insecure --rootpath=/argocd` (`provision/bootstrap/argocd.sh`, Commit `b0759fb`).
- **Gitea-Erreichbarkeit aus k3s:** Der Runner sollte nicht über die öffentliche Gitea-Domain mit Authentik-Forward-Auth gehen, sondern intern über das Docker-Bridge-Gateway. Die Varianten Service+Endpoints, Service+EndpointSlice und `socat`-Proxy-Pod sind in LL-005 beschrieben; übrig blieb der direkte Bridge-Zugriff.
- **Ziel des Edge-Designs:** Kubernetes-Workloads unter frei wählbaren FQDNs (auch über mehrere DNS-Zonen) erreichbar machen, mit automatischen Zertifikaten, ohne manuelle Traefik-Änderung pro App, GitOps-fähig, optional Authentik für menschliche UIs, und ohne öffentlich erreichbaren k3s-Traefik/k3s-API.

## Was wir gebaut/gemacht haben

### 1. ArgoCD hinter Docker-Traefik (`/argocd`)
- `argocd/vps25/argocd-ingress.yaml`: Ingress ohne `host`, `ingressClassName: traefik`, Pfad `/argocd` (Prefix) auf `argocd-server:80`. Kommentar: Docker-Traefik besitzt Hostnames und TLS; Kubernetes routet nur per Pfad.
- `b0759fb` erweitert `provision/bootstrap/argocd.sh` um `ARGOCD_INSECURE` und `ARGOCD_ROOTPATH`, die als `server.extraArgs` (`--insecure`, `--rootpath=/argocd`) gesetzt werden. Der Root-App-Eintrag `argocd/root.vps25.yaml` synchronisiert `argocd/vps25` vom Branch `main` (Verzeichnis rekursiv, automatisch, prune/selfHeal). Für Tests auf einem anderen Branch müssen Root-App und Child-Apps denselben `targetRevision` nutzen, sonst fehlen die Pfade.

### 2. Edge-Design: Plan A und Plan B
- **Plan A – Docker-Traefik als einziger Edge:**
  - Docker-Traefik nutzt `providers.kubernetesIngress` mit `ingressClass: "traefik-edge"` und liest Kubernetes-Ingresses über die k3s-API.
  - Kein Admin-Kubeconfig; nur ein read-only ServiceAccount-Token plus CA, read-only in den Container gemountet, RBAC nach Least Privilege.
  - TLS, ACME (`acme.json`) und Authentik bleiben am Docker-Edge; k3s-Traefik wird für externen Traffic entbehrlich und kann deaktiviert oder als ClusterIP betrieben werden.
  - Netzwerkmodus: Host-Netz empfohlen (API über Loopback, Pod-IPs direkt erreichbar); Bridge-Variante braucht `tls-san` für die Docker-Bridge-Adresse der k3s-API und ggf. `nativeLB`/`nodePortLB`.
- **Plan B – k3s-Traefik behält TLS:**
  - Docker-Traefik reicht TLS per SNI-Passthrough an k3s-Traefik weiter; ein Generator (Host-Script + systemd-Timer oder In-Cluster-CronJob) liest Ingress-Hosts und schreibt eine dynamische SNI-Liste für den File-Provider.
  - Begründung: TCP-Router werden vor HTTP-Routern ausgewertet; ein `HostSNI(*)`-Passthrough würde alle TLS-Verbindungen an k3s schicken und Docker-Hosts die TLS-Terminierung nehmen. Go/RE2 kennt kein negatives Lookahead, daher generierte Host-Liste statt Ausschluss-Regex.
  - Nachteile: eigener Generator, dauerhafter Betriebsaufwand, kein Authentik am Docker-Edge (Passthrough sieht nur SNI), zwei Traefik-Instanzen/Hops, neue Hosts erst nach dem nächsten Generator-Lauf.
- **Nicht als Endlösung** markiert das Design: feste Wildcard-Subdomain, Pfad-Präfixe, `HostSNI(*)`-Catch-all und hostlose Ingresses am Edge.

### 3. IngressClass-Trennung und Mittag-Edge-Test
- `argocd/vps25/traefik-edge-ingressclass.yaml` (Commit `e4c44cf`) legt die `IngressClass` `traefik-edge` mit Controller `traefik.io/ingress-controller` an.
- Rollenverteilung laut Manifest und Edge-Doku:
  - `traefik` → k3s-Traefik für hostlose Pfad-Ingresses (`/argocd`, `/mittag`).
  - `traefik-edge` → Docker-Traefik für Host-Ingresses mit eigener Domain und TLS.
- Der `ingressClass`-Filter im Docker-Provider ist entscheidend: Ohne ihn würde Docker-Traefik hostlose Pfad-Ingresses als Router ohne Host/TLS sehen; solche Router wirken als Catch-all für beliebige Domains.
- **Mittag als erster Edge-Test** (`e4c44cf`): Die App bleibt app-owned im App-Repo (`deploy`-Branch, Digest gepinnt). Echte Domain und öffentliche URL werden als Inline-Kustomize-Patches im ArgoCD-Application-Objekt `argocd/vps25/mittag.yaml` gesetzt (Host des `Ingress` `mittag-host` sowie `GUMPERT_PUBLIC_URL`; `GUMPERT_VAPID_SUBJECT` wurde mit `e4c44cf` ergänzt und mit `502d39b` wieder entfernt). Die App läuft dabei als eine Instanz mit einer SQLite-DB; kein zweites Deployment und keine geteilte DB.
- Die App liest `X-Forwarded-Prefix` pro Request für den Pfad-Zugriff; der Host-Ingress braucht keine Middleware. Der frühere `mittag-root-prefix`-Datei-Middleware-Ansatz wurde entfernt.
- Laut Edge-Doku ist der Test parallel aufgebaut: Pfadzugriff über k3s-Traefik (`/mittag`) und Hostzugriff über Docker-Traefik (`traefik-edge`, TLS via ACME). Die Docker-Traefik-Konfiguration selbst (Provider, EntryPoints, ACME) liegt im read-only IaC-Repo außerhalb von `k8s-apps`.
- Spätere Commits (`efa1358`, `502d39b`, `d2b6e27`) ändern den Host auf eine eigene Domain und passen `GUMPERT_PUBLIC_URL` an; `efa1358` dokumentiert den Wechsel der Mittag-App von der Docker-Domain auf Kubernetes.

### 4. Gitea-/ArgoCD-Credentials und weitere vps25-Apps
- `e3ab8c4`: ArgoCD-Repo-Credentials von einem repo-spezifischen `repository`-Secret (exakte URL) auf **ein** `repo-creds`-Secret für einen dedizierten Gitea-Machine-User umgestellt. Die `repo-creds`-URL ist ein **Präfix** der Application-Repo-URL; der SSH-Key ist ein User-Key, kein Repo-Deploy-Key. Der Befehl steht als Runbook-Hinweis in `annotations.secrets` von `argocd/vps25/mittag.yaml`.
- `14758a0`: YouTube Link Cleaner als weitere app-owned App auf `vps25`. Sie hat keinen Service, keinen Ingress und kein PVC; Health-Endpunkte sind pod-lokal. Das upstream `ExternalSecret` wird per Kustomize-Delete-Patch entfernt, weil kein External Secrets Operator auf `vps25` läuft; das Secret `youtube-cleaner-secrets` wird manuell angelegt und ist nicht ArgoCD-verwaltet (`doc/discord-matrix-link-cleaner.md`, `argocd/vps25/youtube-cleaner.yaml`).

## Was schiefging / Erkenntnisse
- **Öffentliche k3s-Ports sind ein Auth-Bypass.** Die direkt erreichbaren k3s-Traefik-Ports (8080/8443 bzw. NodePorts 32166/30405) und die k3s-API 6443 dürfen nicht öffentlich erreichbar sein. Sofortmaßnahme laut Design: in der Provider-/Host-Firewall blockieren oder auf eine private Schnittstelle/Docker-Bridge beschränken. Ob das tatsächlich umgesetzt wurde, ist im Repo nicht belegt.
- **Hostlose Ingresses dürfen nicht am Edge landen.** Der `traefik-edge`-Filter verhindert Catch-all-Router ohne Host/TLS. Zusätzlich gilt: kein `spec.tls`, wenn Docker-Traefik das Zertifikat per ACME holen soll (`spec.tls` würde ein vorhandenes Secret bevorzugen); cert-manager und Traefik-ACME nicht für dieselben Hosts mischen.
- **Host-Header und Redirects.** Docker-Traefik reicht den ursprünglichen Host weiter; k3s-Ingress/HTTPRoute muss alle verwendeten Hosts kennen, sonst gibt es 404. Wenn k3s-HTTP auf HTTPS umleitet, entsteht beim Edge-Pfad über Port 8080 eine Redirect-Schleife; Abhilfe laut Notizen: Redirect deaktivieren oder 8443 mit `insecureSkipVerify` (doppeltes TLS) als Fallback.
- **Config-Fallstricke im Docker-Edge.** In einer Betriebsnotiz ist ein doppelter Router-Key `k3s` in der dynamischen Config dokumentiert (YAML behält nur einen); außerdem wurden Hostnamen inkonsistent notiert. Beides ist ein Hinweis, Configs zu validieren und Hosts/Traefik-API zu prüfen; der aktuelle Stand der externen Docker-Traefik-Config ist hier nicht einsehbar.
- **Auth für Menschen ≠ Auth für Maschinen.** Authentik/Basic Auth sind für UIs gedacht; APIs, CLIs und WebSockets brauchen einen separaten Hostnamen ohne Forward-Auth oder Port-Forwarding. Bei Plan B ist Forward-Auth am Docker-Edge für k3s-Hosts grundsätzlich nicht möglich.
- **Plan A kostet k8s-API-Zugriff.** Der read-only Token und die RBAC-Verwaltung sind zusätzliche Angriffsfläche; bei Kompromittierung des Traefik-Containers sind erreichbare Secrets lesbar. Single Point of Failure bleibt auf dem Single-Node-Host ohnehin bestehen.
- **Endpoints/EndpointSlice und ArgoCD.** ArgoCD schließt `Endpoints`/`EndpointSlice` standardmäßig aus. Der `socat`-Proxy-Pod umging das, kostete aber einen zusätzlichen Pod und Hop. Der direkte Bridge-Zugriff ist einfacher, ist aber node-lokal und hardcodiert; bei Multi-Node oder anderem Docker-Netz bricht er.
- **`repo-creds`-Präfixfehler.** Symptom `revision deploy must be resolved` bzw. `SSH agent requested but SSH_AUTH_SOCK not-specified` bedeutet meist: ArgoCD findet zur Repo-URL keine Credentials und fällt auf den SSH-Agent zurück, den der repo-server nicht hat. Ursachen: Secret fehlt/falsches Label, URL-Präfix passt nicht (Schema, Port, Pfad), Key gehört nicht zum Machine-User oder User hat keinen Repo-Zugriff, Secret nach repo-server-Start angelegt. Lösung: `repo-creds` mit passendem URL-Präfix, Label `argocd.argoproj.io/secret-type=repo-creds`, danach repo-server neu starten (`argocd/vps25/mittag.yaml`).
- **Doku-Status ist widersprüchlich.** Die Edge-Notizen haben den Stand „Plan A in Umsetzung; Edge-Test mit Mittag (2026-12-14)“, Commit `1a2af4e` heißt „docker-traefik partly working“. Andere Notizen enthalten noch Aussagen, ArgoCD brauche die Route nicht und der Bootstrap nutze ClusterIP/Port-Forward, während die UI unter `/argocd` beschrieben ist. Das sollte am laufenden Cluster geprüft und bereinigt werden.

## Nachtrag 2026-12-15 – Provider- und IngressClass-Debugging

- **Standard-Ingress = `kubernetesIngress`.** Der `kubernetesCRD`-Provider ist
  für `IngressRoute`/`Middleware` zuständig; eine Änderung seiner
  `ingressClass` beeinflusst einen normalen `networking.k8s.io/v1`-Ingress
  nicht. Der Klassenfilter ist still: Fehlt der Router, zuerst
  `spec.ingressClassName` und `providers.kubernetesIngress.ingressClass`
  vergleichen.
- **Token-File exakt schreiben.** Ein trailing Newline im Token-File führt zu
  `net/http: invalid header field value for "Authorization"`; der Request wird
  gar nicht gesendet. Token ohne CR/LF bereitstellen.
- **API-SAN prüfen.** Der extern genutzte Endpoint (Docker-Bridge oder Host)
  muss im k3s-API-Zertifikat als SAN enthalten sein, sonst `x509`-Fehler.
- **Klassen trennen.** `traefik` bleibt für hostlose Pfad-Ingresses
  (k3s-Traefik); `traefik-edge` ist für Host-Ingresses mit TLS am
  Docker-Traefik. Das verhindert hostlose Catch-all-Router am Edge.
- **Nicht jede Host-Ingress braucht eine Middleware.** Wenn die kanonische
  Public-URL bereits der Root-Host ist, rendert die App `<base href="/">`
  ohne Header. Eine zusätzliche File-Middleware nur für einen Host ist
  überflüssig; der Pfad-Zugriff braucht weiterhin `X-Forwarded-Prefix`.
- **Stand:** Der Host-Router wurde vom Provider mit dem Ingress-Host erzeugt;
  ein fehlendes Middleware-Objekt blockierte ihn zunächst. Nach Entfernen der
  unnötigen Middleware ist kein neuer Fehler protokolliert, aber ACME-
  Zertifikat, DNS und End-to-End-Aufruf sind noch nicht formal verifiziert.

## Evidenz (Commits/Dateien)
- **Commits:**
  - `a6d3756` – ArgoCD-Bootstrap und GitOps-Init für `vps25`, Root-App und Ingress.
  - `b0759fb` – Argocd-Ingress `/argocd` und `--insecure`/`--rootpath` im Bootstrap.
  - `f8ea3f2`, `25282a4`, `47ec5a4` – Gitea-Endpunkt über EndpointSlice, Proxy-Pod, direkter Bridge-Zugriff.
  - `e3ab8c4` – Konsolidierung auf `repo-creds`-Präfix.
  - `1a2af4e` – Edge-Design-Dokument (Plan A/B) und „docker-traefik partly working“.
  - `e4c44cf` – `traefik-edge`-IngressClass und Mittag-Edge-Ingress-Patches.
  - `14758a0` – app-owned YouTube Link Cleaner auf `vps25`.
  - `efa1358`, `502d39b`, `d2b6e27` – spätere Domain-/Env-Anpassungen für Mittag.
- **Dateien:**
  - `argocd/vps25/traefik-edge-ingressclass.yaml`, `argocd/vps25/argocd-ingress.yaml`, `argocd/vps25/mittag.yaml`, `argocd/root.vps25.yaml`, `argocd/vps25/youtube-cleaner.yaml`.
  - `overlays/vps25/gitea-runner/patches/configmap-env.yaml`, `provision/bootstrap/argocd.sh`.
  - `doc/discord-matrix-link-cleaner.md`, `doc/gitea-runner.md`, `doc/feature-tests.md`, `SPEC.md`, `README.md`.

## Öffentliche Evidenz (GitHub)

Seit Commit `6bc5da7` (2026-12-15) sind die zugehörigen Manifeste und Doku im öffentlichen Export enthalten:
- `argocd/vps25/`, `argocd/root.vps25.yaml`, `overlays/vps25/`
- `provision/bootstrap/argocd.sh`, `doc/gitea-runner.md`, `doc/feature-tests.md`

Die oben genannten Commit-Hashes (`a6d3756`, `e3ab8c4`, …) sind Herkunftsnachweise aus der nicht-öffentlichen Entwicklungshistorie; die öffentliche Evidenz sind die Dateien im öffentlichen Repo seit `6bc5da7`.

## Offene Fragen / noch zu verifizieren
- Welcher Plan ist entschieden bzw. produktiv: Plan A, Plan B oder noch der Pfad-Ingress-Zwischenstand? Der Status „Plan A in Umsetzung“ und „partly working“ ist kein Nachweis eines abgeschlossenen Rollouts.
- Sind die k3s-Traefik-NodePorts (32166/30405) und die k3s-API 6443 von außen tatsächlich blockiert? Gibt es Belege in Form von Firewall-Regeln oder Tests?
- Wurde k3s-Traefik deaktiviert oder auf ClusterIP umgestellt? Ist der `traefik`-Ingress für `/argocd` noch aktiv, und wie ist die ArgoCD-UI aktuell wirklich erreichbar (Edge-Pfad vs. Port-Forward)?
- Ist der Docker-Traefik-Provider im externen IaC-Repo auf `ingressClass: "traefik-edge"` umgestellt, und läuft Docker-Traefik im Host- oder Bridge-Netz? Dafür gibt es in diesem Repo keine Dateien.
- Welche Traefik-Version läuft im Docker-Stack? Funktioniert ACME/HTTP-01 für die neuen Hosts? Wurde die doppelte Router-Key-Config bereinigt?
- Wurden die dokumentierten Testfälle EDGE-A-01…10 bzw. EDGE-B-01…10 jemals ausgeführt? In `doc/feature-tests.md` fehlen `vps25`/Edge-Einträge komplett.
- Ist der Domain-Cutover aus `efa1358`/`d2b6e27` verifiziert (DNS, TLS, Host-Header, `GUMPERT_PUBLIC_URL`)? Warum wurde `GUMPERT_VAPID_SUBJECT` aus dem Override entfernt – wird es nicht mehr gebraucht oder kommt es aus dem App-Repo?
- Welche Secrets/Configs für die app-owned Apps sind außerhalb des Repos wirklich angelegt (z. B. `gitea-pull`, `youtube-cleaner-secrets`)? Das Repo dokumentiert nur die Kommandos.

## Interview-/Explain-back-Fragen
1. Warum ist ein hostloser Ingress am Docker-Edge gefährlich, und wie verhindert die `IngressClass`-Trennung das?
2. Ein neuer Kubernetes-Host gibt am Edge einen 404 oder eine Redirect-Schleife. Welche Ursachen kommen aus dem Design in Frage, und wie prüfst du sie?
3. Erkläre den Unterschied zwischen Plan A und Plan B: Wer terminiert TLS, wer verwaltet Zertifikate, und welcher Plan erlaubt Authentik am Edge?
4. Warum kann Plan B nicht einfach `HostSNI(*)` als Catch-all verwenden?
5. Warum sind die öffentlich erreichbaren k3s-Traefik-NodePorts ein Sicherheitsproblem, obwohl Docker-Traefik doch Auth macht?
6. ArgoCD meldet `revision deploy must be resolved` mit `SSH_AUTH_SOCK not-specified`. Welche Rolle spielt das `repo-creds`-URL-Präfix, und wie debugst du das?
