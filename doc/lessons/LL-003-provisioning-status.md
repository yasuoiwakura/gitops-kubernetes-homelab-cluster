---
id: LL-003
title: Provisioning-Status, Benchmarks und Git-Metadaten
status: approved
tags:
  - provisioning
  - observability
  - cloud-init
evidence:
  - file: provision/pve/k8s-vm/README.md
  - file: provision/pve/k8s-vm/k8s-cloud-init.yaml
  - file: provision/pve/k8s-vm/create-k8s-vm.sh
  - file: provision/pve/k8s-vm/default.conf
  - file: doc/feature-tests.md
---

# LL-003 – Provisioning-Status, Benchmarks und Git-Metadaten

**Status:** approved

## Kurzfassung

Beim Login möchte ich wissen ob und wie weit die MaschineBetriebsbereit ist - auf einem ausgelasteten homelab host Hypervisor ohne Golden Image können das schon mal 30 Minuten pro VM sein.

- `provision-status` ist ein per Cloud-init in die VM geschriebenes
  Shell-Script, das Fortschritt und Dauer der VM-Provisionierung sowie die
  Herkunft der verwendeten Dateien anzeigt: Cloud-init-Phase, Schritt `x/6`,
  Laufzeit, Git-Repo/Branch/Commit/Datum/Dirty-Flag und SHA256-Kurz-Hashes von
  Script, Config und Cloud-init-Template.
- Daten liegen in `/var/lib/provisioning/start.env` (vom Host-Script
  erzeugte, unveränderliche Basis) und `/var/lib/provisioning/state.env`
  (Kopie plus von `provision-stage` angehängte Zeitstempel/Marker).
- Modi: Vollansicht (Default), `--short` (für Login/Watch) und `--benchmark`
  (Dauer je Phase). Bei `PROVISION_STATUS=true` ruft
  `/etc/profile.d/99-provision-status.sh` bei interaktivem Login automatisch
  `provision-status --short` auf.
- Der `done`-Marker wird nur geschrieben, wenn zentrale Health-Checks bestehen
  (API `/readyz`, Helm, ggf. Calico, ggf. ArgoCD-Pods Ready). Fehlt er,
  obwohl Cloud-init fertig ist, warnt das Script vor einem unvollständigen
  `runcmd`.
- **Ehrliche Einordnung:** Alle sechs Feature-Tests `PROV-01` bis `PROV-06`
  stehen in `doc/feature-tests.md` auf `UNTESTED`. Reboot-, Interrupt- und
  Benchmark-Verhalten ist also implementiert und dokumentiert, aber nicht
  durch dokumentierte Testergebnisse belegt.

## Ausgangslage

- Die VM-Provisionierung dauert je nach `PACKAGE_UPGRADE`, Disk und Netz
  mehrere Minuten (`provision/pve/k8s-vm/README.md`: „Wait 5-15 minutes“).
  Während des Boots lief die Beobachtung bisher über Konsole bzw.
  `/var/log/cloud-init-output.log`.
- Zusätzlich zur reinen Dauer stellte sich die Frage der Reproduzierbarkeit:
  Welcher Git-Stand und welche Datei-Hashes wurden für eine VM verwendet?
  Das ist besonders relevant, wenn Dateien per `scp` auf den PVE-Host kopiert
  wurden und dort kein Git-Checkout existiert.
- Erste Iteration war `428d2f4` („repo-specific provisioning-status-script“)
  mit `/etc/provisioning.env` und `/var/lib/provisioning/stages`; `e95138a`
  („improve provisioning status“) stellte auf `start.env`/`state.env`,
  Schritte `x/6`, Laufzeit und `--benchmark` um. In `9577f4e` wurde das
  zusammen mit Feature-Tests, Helm, ArgoCD und `K8S_CONVENIENCE` integriert.
- Später kamen Änderungen für Calico (`1841c87`), öffentliche Configs
  (`08d03c2`, `46896f4`) und das ArgoCD-Timing (`6bee614`) hinzu.

## Was wir gebaut/gemacht haben

### Host-Seite: Metadaten in `create-k8s-vm.sh`

- Validiert `PROVISION_STATUS` (`true|false`, Default `false`) und setzt
  `PROVISION_ROLE` (Default `k8s-vm`).
- Sammelt vor dem Rendern des Cloud-init-Templates:
  - `SCRIPT_FILE`, `SCRIPT_SHA256` (Hash des laufenden Scripts),
  - `CONF_FILE`, `CONF_SHA256` (Hash der Config),
  - `TEMPLATE_FILE`, `TEMPLATE_SHA256` (Hash des Cloud-init-Templates),
  - `PROVISION_START` (ISO-Zeit UTC) und `PROVISION_START_EPOCH` (Unix-Zeit).
- Ermittelt Git-Metadaten, falls `SCRIPT_DIR` in einem Git-Worktree liegt:
  `REPO_NAME` (Basename des Repo-Roots), `GIT_BRANCH`, `GIT_COMMIT`
  (short), `GIT_COMMIT_DATE` (`%cI`), `GIT_DIRTY` (`yes`/`no`). Ohne
  Git-Checkout gibt es einen Hinweis und alle Git-Felder werden `unknown`.
- Ersetzt alle Platzhalter im Cloud-init-Template per `sed` (mit Escaping für
  `&`, `|`, `\`) und schreibt das Ergebnis als Snippet für die VM. Dadurch
  landen die Werte in `/var/lib/provisioning/start.env` im Vendor-Data.

### VM-Seite: `provision-stage` und `provision-status`

- `bootcmd` legt `/var/lib/provisioning` (und `/etc/argocd`) an.
- `write_files` installiert:
  - `/usr/local/bin/provision-stage` (Mode 0755): schreibt Stage-Marker.
  - `/usr/local/bin/provision-status` (Mode 0755): liest und formatiert die
    Daten.
  - `/var/lib/provisioning/start.env` (Mode 0644): Basis-Metadaten.
  - `/etc/profile.d/99-provision-status.sh`: Login-Hook, der `start.env`
    sourced und bei `PROVISION_STATUS=true` `provision-status --short` ausführt.
- `provision-stage <stage>`:
  - Beim Aufruf `start` wird `start.env` nach `state.env` kopiert; existiert
    `state.env` noch nicht, wird sie aus `start.env` erzeugt.
  - Hängt `PROVISION_TS_<STAGE>="<epoch> <iso>"` an `state.env` an.
  - Bei `done` kommen zusätzlich `PROVISION_DONE="<iso>"` und
    `PROVISION_DONE_EPOCH="<epoch>"` hinzu.
- Marker im `runcmd`-Ablauf (`k8s-cloud-init.yaml`):
  1. `start` – am Anfang von `runcmd`,
  2. `packages` – nach nerdctl-Installation, vor Kubernetes-Repo/Installation,
  3. `kubeadm` – nach `kubeadm init` und den ersten `kubectl get`-Aufrufen,
  4. `flannel` oder `calico` – nach dem CNI-Block,
  5. `helm` – nach der Helm-Installation,
  6. `done` – nur wenn die kombinierte Health-Bedingung erfolgreich ist.
- `provision-status`:
  - Liest `state.env`, falls lesbar, sonst `start.env`, sonst Ausgabe
    `provisioning: no data (...) missing`.
  - Stage-Ermittlung über Prioritätsreihenfolge
    `DONE HELM FLANNEL CALICO KUBEADM PACKAGES START` (erster gesetzter
    Marker gewinnt) und Mapping auf Schritte:
    | Stage | Anzeige |
    |---|---|
    | (kein Marker / vor `start`) | `1/6 cloud-init packages` |
    | `START` | `2/6 base` |
    | `PACKAGES` | `3/6 kubeadm` |
    | `KUBEADM` | `4/6 <cni>` (`flannel` oder `calico`) |
    | `FLANNEL`/`CALICO` | `5/6 helm` |
    | `HELM` | `6/6 finalize` |
    | `DONE` | `6/6 done` |
  - `done`-Erkennung: `PROVISION_DONE` und `PROVISION_DONE_EPOCH` gesetzt →
    Status `done`, Dauer = `DONE_EPOCH - START_EPOCH`; sonst `running`,
    Laufzeit = `now - START_EPOCH`.
  - Vollansicht: Host, `Type` (`PROVISION_ROLE`), `CNI`, Git-Zeile (oder
    `unknown`, inkl. `dirty`), Config-Hash, Script-/Template-Hashes
    (12 Zeichen), Cloud-init-Status (aus `cloud-init status`), `Step x/6`,
    Start/Ende/Duration bzw. Elapsed, Warnung bei fehlendem Done-Marker,
    Log-Pfad bei Cloud-init-Fehler, Datenpfade.
  - `--short`: eine Zeile Status/Step/Elapsed bzw. `done`-Dauer; nur wenn
    Git-Branch bekannt ist (`GIT_BRANCH` gesetzt und nicht `unknown`), eine
    zweite Zeile `git: <repo>/<branch>@<commit> (<datum>)`; bei fehlendem
    Done-Marker und `cloud-init status: done` eine Warnung
    `cloud-init done but no done marker - runcmd incomplete`.
  - `--benchmark`: Deltas zwischen `PROVISION_START_EPOCH` und
    `PROVISION_TS_START` („pre-runcmd“), danach `base`, `kubeadm`, CNI
    (`flannel`/`calico`), `helm`, `finalize` (`PROVISION_TS_DONE`), optional
    laufender „current“-Wert und `total`.
- **Done-Bedingung** in `k8s-cloud-init.yaml`: `kubectl get --raw /readyz`,
  `helm version`, bei `CNI=calico` zusätzlich Rollout-Status von
  `calico-node`, bei `ARGOCD_ENABLED=true` zusätzlich `Ready`-Pods für
  `argocd-server` und `argocd-application-controller` (jeweils mit Timeout).
  Das Ganze ist mit `|| true` abgesichert, sodass ein fehlgeschlagener Check
  `cloud-init` nicht als Fehler beendet, aber auch keinen `done`-Marker
  schreibt.

## Was schiefging / Erkenntnisse

- **Reproduzierbarkeit trotz fehlendem Git-Checkout:** Git-Metadaten sind nur
  verfügbar, wenn `create-k8s-vm.sh` aus einem Git-Checkout auf dem PVE-Host
  gestartet wird. Bei per `scp` kopierten Dateien stehen Git-Felder auf
  `unknown`; die SHA256-Hashes von Script, Config und Template identifizieren
  den verwendeten Stand trotzdem eindeutig (README, Script).
- **Warum zwei Dateien?** `start.env` bleibt als unveränderliche Basis der
  vom Host injizierten Werte erhalten; `state.env` startet als Kopie und wird
  um Zeitstempel und Done-Marker ergänzt. So kann ein laufender oder
  abgebrochener Lauf erkannt werden, ohne die Startmetadaten zu verlieren.
- **Abbruch/Interrupt-Erkennung als Design, nicht als Test:** Wenn
  `cloud-init status` `done` meldet, aber kein `PROVISION_DONE` in
  `state.env` steht, gibt `provision-status` die Warnung
  `cloud-init done but no done marker - runcmd incomplete` aus. Das ist die
  Heuristik für einen mitten in `runcmd` abgebrochenen Lauf; der zugehörige
  Test `PROV-05` ist `UNTESTED`.
- **Daten liegen nicht in `/run`:** `/var/lib/provisioning` ist bewusst
  persistent gewählt, damit `start.env`/`state.env` einen Reboot überstehen
  (`doc/feature-tests.md`, `PROV-02`: „Must survive reboot“). Auch das ist
  nicht durch ein dokumentiertes Testergebnis belegt.
- **Done-Marker erst nach Readiness:** ArgoCD wurde in `6bee614` von
  Helm-`--wait` auf explizite Rollout-/Pod-Waits umgestellt, weil das Timing
  Probleme machte; gleichzeitig wurde die `done`-Bedingung von einem
  bloßen `kubectl get deployment argocd-server` auf `Ready`-Checks für
  `argocd-server` und `argocd-application-controller` verschärft. RAM wurde
  auf 3 GB erhöht und der `PACKAGE_UPGRADE`-Toggle eingeführt. Ein fehlender
  Done-Marker kann daher auch „Cluster läuft, aber ArgoCD/Calico noch nicht
  ready“ bedeuten und nicht nur „abgebrochen“.
- **Calico-Unterstützung:** `1841c87` ergänzte `CALICO` als Stage in
  `provision-status`, `CNI` im Start-Env, CNI-abhängige Labels/Benchmarks und
  die `calico-node`-Prüfung in der Done-Bedingung.
- **Schalter `PROVISION_STATUS` steuert nur die Login-Anzeige:** Laut
  Cloud-init-Template werden `provision-stage`, `provision-status`,
  `start.env` und der Profile-Hook immer geschrieben; der Hook prüft
  `PROVISION_STATUS=true`, bevor er `--short` ausführt. Die README-Formulierung
  „`PROVISION_STATUS=true` installs `provision-status`“ ist dagegen unscharf;
  `PROV-04` beschreibt korrekt „hook present but login shows nothing; manual
  `provision-status` still works“ (`UNTESTED`). Das öffentliche
  `default.conf` setzt `PROVISION_STATUS=true` (`46896f4`), der Script-Default
  ist `false`.
- **Kleine Code-Beobachtung zum Dirty-Flag:** `create-k8s-vm.sh` ermittelt
  `GIT_DIRTY` mit `git -C "$SCRIPT_DIR" status --porcelain -- .`. Das
  Pathspecial `.` ist relativ zu `$SCRIPT_DIR`; damit werden vermutlich nur
  Änderungen unterhalb des Script-Verzeichnisses erfasst, nicht im gesamten
  Repo. Ob das beabsichtigt ist, sollte geprüft werden.
- **`--short` druckt die Git-Zeile nur bei bekannten Metadaten:** Die
  README beschreibt zwei Zeilen; im Code wird die zweite Zeile nur ausgegeben,
  wenn `GIT_BRANCH` gesetzt und nicht `unknown` ist. In der Vollansicht steht
  dann `Git: unknown`.
- **Tests bleiben der Engpass:** `doc/feature-tests.md` ist ausdrücklich die
  Quelle für „was wurde wirklich verifiziert“ und hält fest, dass ein
  gemergter Commit keine getestete Funktion bedeutet. Für den Status sind
  `PROV-01`–`PROV-06` (Status während/nach Provisionierung, Git-Metadaten,
  Disabled-Switch, Interrupt-Erkennung, Fast-Config) alle `UNTESTED`.
  `HELM-01` und einige `CONV-*`-Tests sind `PASS`, betreffen aber nicht die
  Status-Funktion.

## Evidenz (Commits/Dateien)

**Dateien**

- `provision/pve/k8s-vm/k8s-cloud-init.yaml` – `write_files` für
  `provision-stage`, `provision-status`, `start.env`, Profile-Hook;
  Stage-Aufrufe in `runcmd`; Done-Bedingung; `bootcmd`.
- `provision/pve/k8s-vm/create-k8s-vm.sh` – Einsammeln und Einsetzen der
  Git-/Hash-/Start-Metadaten, `PROVISION_STATUS`/`PROVISION_ROLE`-Defaults.
- `provision/pve/k8s-vm/README.md` – Abschnitt „Provisioning Status“:
  Schritte, Datenpfade, Kommandos, Git-Metadaten-Hinweis.
- `provision/pve/k8s-vm/default.conf` – `PROVISION_STATUS=true`,
  `PROVISION_ROLE="k8s-vm"`.
- `provision/pve/k8s-vm/HANDOFF.md` – Eintrag unter „RECENT ADDITIONS“ zu
  Status, Benchmark und Datenpfaden.
- `doc/feature-tests.md` – Abschnitt 6 „Provisioning Status“ (`PROV-01`–`PROV-06`,
  alle `UNTESTED`).

**Commits**

- `428d2f4` – erste Version des provisioning-status-Scripts (noch mit
  `/etc/provisioning.env` und `/var/lib/provisioning/stages`).
- `e95138a` – Umbau auf `start.env`/`state.env`, Schritte `x/6`, Elapsed und
  `--benchmark`.
- `9577f4e` – Squash-Commit mit Status-Helfern, Feature-Tests, Helm,
  ArgoCD, `K8S_CONVENIENCE` und Kubernetes 1.36.
- `6bee614` – ArgoCD-Timing/Readiness, RAM 3 GB, `PACKAGE_UPGRADE`-Toggle;
  verschärfte `done`-Bedingung; Ergänzung `PROV-06` in den Feature-Tests.
- `1841c87` – Calico: `CALICO`-Stage, `CNI` im Start-Env, `calico-node` in
  der Done-Bedingung.
- `08d03c2` – öffentliche Beispiele und `LXC-*`-Tests; Feature-Tests
  aktualisiert.
- `46896f4` – öffentliche Configs, u. a. `PROVISION_STATUS=true` in
  `default.conf`; Squash mit den ArgoCD-/Status-Anpassungen.
- `6fb81ac` – Doku/Beispiele bereinigt (öffentliche Config-Namen statt
  privater Namen, HANDOFF als historisch markiert).

## Öffentliche Evidenz (GitHub)

- `e496a18` (2026-09-18) legte den VM-Pfad an, jedoch noch ohne `provision-status`/`provision-stage`.
- `5afdaca` (2026-11-03) fügte die Status-Helfer in `provision/pve/k8s-vm/k8s-cloud-init.yaml` und die Tests `PROV-01`–`PROV-06` in `doc/feature-tests.md` ein.
- `9924bea` (2026-11-03) übernahm diese Helfer unverändert in den letzten öffentlichen Stand; die oben genannten privaten Commits sind Herkunftsnachweise.

## Offene Fragen / noch zu verifizieren

- **Reboot/Interrupt real:** Übersteht `state.env` den finalen Reboot
  (`power_state`), und zeigt `provision-status` danach korrekt `done`,
  `Duration` und Benchmark? (`PROV-02`, `UNTESTED`).
- **Abgebrochener Lauf:** Tritt die Warnung
  `cloud-init done but no done marker - runcmd incomplete` bei einem echten
  Interrupt/Teilfehler tatsächlich wie erwartet auf? (`PROV-05`, `UNTESTED`).
- **Status während des Laufs:** Zeigt `--short` live die erwarteten Schritte
  inkl. Cloud-init-Paketphase an, und passt die Schritt-Zuordnung (1/6 bis
  6/6) zur Realität? (`PROV-01`, `UNTESTED`).
- **Git-Metadaten:** Werden `REPO_NAME`, `GIT_BRANCH`, `GIT_COMMIT`,
  `GIT_COMMIT_DATE`, `GIT_DIRTY` im Git-Checkout korrekt in `start.env`
  geschrieben, und sind sie bei `scp`-Kopien wirklich `unknown`?
  (`PROV-03`, `UNTESTED`).
- **Dirty-Flag:** Erfasst `git status --porcelain -- .` wirklich nur das
  Script-Verzeichnis statt des ganzen Repos? Falls ja, ist das gewünscht oder
  ein Bug?
- **Disabled-Switch:** Bleibt der Login bei `PROVISION_STATUS=false` leer,
  während manuelles `provision-status` funktioniert? (`PROV-04`, `UNTESTED`).
- **Fast-Config:** Führt `default-fast.conf` real zu `package_upgrade: false`
  und spürbar kürzerer Laufzeit? (`PROV-06`, `UNTESTED`).
- **Done-Bedingung in der Praxis:** Wie verhält sich der Status, wenn ArgoCD
  oder Calico langsam startet oder ein Timeout greift? Bleibt der Status
  dauerhaft `running` mit Warnung, und ist das für Nutzer klar genug?
- **README-Präzisierung:** Sollte der Satz „`PROVISION_STATUS=true` installs
  `provision-status`“ an den Code angepasst werden (Dateien werden immer
  installiert, der Schalter steuert nur die Login-Ausgabe)?

## Interview-/Explain-back-Fragen

1. Warum gibt es zwei Dateien `start.env` und `state.env`, und wer schreibt
   welche?
2. Wie ermittelt `provision-stage` einen Zeitstempel, und was passiert beim
   Aufruf mit `start` bzw. `done`?
3. Wie erkennt `provision-status`, dass `runcmd` abgebrochen wurde, obwohl
   Cloud-init `done` meldet?
4. Welche Bedingungen müssen erfüllt sein, damit `provision-stage done`
   geschrieben wird – und warum ist das Script trotzdem mit `|| true`
   abgesichert?
5. Wie funktioniert `provision-status --benchmark`, und was misst der
   Abschnitt „pre-runcmd“?
6. Warum zeigen Git-Felder bei per `scp` kopierten Dateien `unknown`, und
   welche Absicherung bleibt dann noch?
7. Welche `PROV-*`-Tests würdest du zuerst ausführen, um die Funktion wirklich
   freizugeben, und warum?
8. Was ist der Unterschied zwischen `PROVISION_STATUS=false` und einem
   fehlenden `provision-status`-Binary laut aktuellem Template?
