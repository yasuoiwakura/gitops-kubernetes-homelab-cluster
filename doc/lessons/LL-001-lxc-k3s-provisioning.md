---
id: LL-001
title: LXC/k3s-Provisionsfallen
status: approved
tags:
  - provisioning
  - proxmox
  - lxc
  - k3s
evidence:
  - file: doc/lxc-k3s.md
  - file: provision/provision-pve-lxc.sh
  - file: provision/provision-cluster.sh
  - file: provision/README.md
  - file: provision/default-lxc.conf
  - file: provision/example.conf
  - file: doc/feature-tests.md
---

# LL-001 – LXC/k3s-Provisionsfallen

**Status:** approved

## Kurzfassung

- Der LXC-Pfad provisioniert k3s in einem **privilegierten Debian-13-LXC** auf
  Proxmox VE per Bash-Script (`provision/provision-pve-lxc.sh`), optional mit
  Helm und ArgoCD. `doc/lxc-k3s.md` beschreibt dieselben Schritte manuell
  (Schritte 0–13).
- Die wichtigsten Fallen: privilegierter Container als Sicherheitskompromiss,
  spezielle `lxc.*`-Einstellungen, `/dev/kmsg`-Workaround und
  `mount --make-rshared /`, Data-Mount-Preflight per `lxc.hook.pre-start`,
  Snapshot-Einschränkungen bei Bind-Mounts.
- Mehrere Stellen wirken idempotent, sind aber nur Heuristiken (z. B. werden
  bei Schritt 2 nur einzelne Zeilen geprüft). Außerdem wird `K3S_VERSION` in
  den Configs deklariert, vom Script aber nicht verwendet, und ein normaler
  Komplettlauf startet bei Schritt 1 – Schritt 0 (Template-Download) wird nur
  mit `--step 0` ausgeführt.
- Im aktuellen Baum liegen zwei LXC-Scripts: das weiterentwickelte
  `provision-pve-lxc.sh` und das alte deutsche `provision-cluster.sh` aus der
  Frühphase (Commit `52b7801`, vor dem Rename in `7cc4b3d`), das über die
  Branch-/Merge-Historie im Baum erhalten blieb.
- Die LXC-Feature-Tests `LXC-01` bis `LXC-04` stehen in
  `doc/feature-tests.md` weiterhin auf `UNTESTED`.

## Ausgangslage

- Ziel: ein k3s-Cluster (plus Helm und optional ArgoCD) in einem Proxmox-LXC
  statt auf einer VM. Das manuelle Vorgehen ist in `doc/lxc-k3s.md`
  dokumentiert; das Script soll dieselben Schritte 0–13 automatisieren und
  per `--step N` ab einer Stelle fortsetzbar sein (`provision/README.md`).
- Laut `doc/lxc-k3s.md` braucht k3s `--unprivileged 0`, weil Rootfs-Zugriff und
  Bind-Mounts in unprivilegierten LXCs ohne aufwändige UID-Mappings nicht
  funktionieren. Der Preis ist deutlich reduzierte Isolation.
- Configs werden als Shell-Dateien gesourct (`source "$CONFIG"`), enthalten also
  Variablen wie `VMID`, `HOSTNAME`, `UNPRIVILEGED`, `DATA_MOUNT_SRC`,
  `ARGOCD_ENABLED` usw. Öffentliche Beispiele: `provision/default-lxc.conf`
  (generisch, ohne ArgoCD) und `provision/example.conf` (Template mit
  Platzhaltern). Die private Cluster-Config ist nicht Teil des öffentlichen
  Exports.
- Historisch entstand das Script als `provision/provision-cluster.sh`
  (`d2ac340`, `74d2381`, `52b7801`) und wurde in `7cc4b3d` in
  `provision-pve-lxc.sh` umbenannt. Später wurde es englisch überarbeitet
  (`b3df8a9`) und um öffentliche Beispiele, `--yes` und
  `ARGOCD_ENABLED` erweitert (`08d03c2`, `6fb81ac`).

## Was wir gebaut/gemacht haben

- **Manueller Leitfaden** `doc/lxc-k3s.md`: LXC-Erstellung, LXC-Konfiguration
  für k3s, `/dev/kmsg`-Symlink und `mount --make-rshared /` in `/etc/rc.local`,
  k3s-Installation mit `--disable=traefik` und `--write-kubeconfig-mode=644`,
  kubeconfig, Helm, ArgoCD (Chart-Version gepinnt), SSH-Key/Repo-Anbindung,
  Root-App in ArgoCD, Data-Mount-Preflight und Snapshot-Hinweis.
- **Automatisierung** `provision/provision-pve-lxc.sh`:
  - CLI: `<config>`, `--step N`, `--list`, `--yes`/`-y`; Konfiguration per
    `source`; Cluster-Name wird aus dem Config-Dateinamen abgeleitet.
  - `ARGOCD_ENABLED` muss `true` oder `false` sein; bei `true` ist
    `GITEA_REPO_URL` Pflicht. Ist es `false`, werden die Schritte 7, 8 und
    10–13 übersprungen und am Ende `ArgoCD: disabled` ausgegeben.
  - Sicherheitsabfrage bei `UNPRIVILEGED=0`: interaktiv `Continue? [y/N]`,
    nicht-interaktiv Abbruch mit Hinweis auf `--yes` oder
    `I_DONT_CARE_PRIVILEGED_CONTAINERS_ARE_INSECURE=true`.
  - Schritt 0: Template per `pveam` prüfen/downloaden.
  - Schritt 1: `pct create` mit Config-Werten; existiert der Container bereits,
    wird abgebrochen, außer `IGNORE_EXISTING_CONTAINER=true`. SSH-Keys werden
    aus `authorized_keys` ohne Kommentarzeilen in eine temporäre Datei gefiltert.
  - Schritt 2: `lxc.apparmor.profile: unconfined`,
    `lxc.cgroup.devices.allow: a`, leeres `lxc.cap.drop:` und
    `lxc.mount.auto: proc:rw sys:rw` vor `rootfs` einfügen (alte gleiche Zeilen
    werden vorher entfernt). Zusätzlich werden `lxc.hook.pre-start` (aus
    `PREFLIGHT_CHECK_SCRIPT`) und `mp0` (aus `DATA_MOUNT_SRC`/`DATA_MP`) immer
    vor der Idempotenz-Prüfung ergänzt, danach `pct start`.
  - Schritt 3: `apt update`, optional `apt upgrade` (`APT_UPGRADE`), Pakete aus
    `PACKAGES`; `/etc/rc.local` mit `/dev/kmsg`-Symlink auf `/dev/console` und
    `mount --make-rshared /`; PS1-Label in `/root/.bashrc`, danach Reboot.
  - Schritt 4: k3s per `get.k3s.io`, optional `--disable=traefik`,
    immer `--write-kubeconfig-mode=644`.
  - Schritt 5: kubeconfig nach `/root/.kube/config` (Mode 600) und
    `KUBECONFIG` in `/root/.bashrc`.
  - Schritt 6: Helm per offiziellem `get-helm-3`-Script.
  - Schritte 7/8: ArgoCD per Helm-Chart (`ARGOCD_CHART_VERSION`, Default
    `10.11.6`), Service-Modus `NodePort`/`LoadBalancer`/`ClusterIP`,
    NodePort-Patch auf `ARGOCD_NODEPORT` (HTTP `30081`).
  - Schritte 10–13: SSH-Key auf dem PVE-Host erzeugen und in den LXC kopieren,
    ArgoCD-CLI installieren, Login mit Initial-Admin-Secret, Gitea-Hostkey per
    `ssh-keyscan` + `argocd cert add-ssh`, Repo-Server neu starten,
    `argocd repo add`, Root-Application `root` mit Pfad
    `argocd/$CLUSTER_NAME`, `prune: true`, `selfHeal: true`.
- **Öffentliche Configs**: `default-lxc.conf` (generische Werte,
  `ARGOCD_ENABLED=false`, leere Data-Mount-/Preflight-Variablen) und
  `example.conf` (dokumentiertes Template mit `YOUR_*`-Platzhaltern,
  `ARGOCD_ENABLED=true`, Data-Mount und Preflight als Platzhalter).
- **Feature-Tests**: In `08d03c2` wurden `LXC-01` (Prompt), `LXC-02` (`--yes`),
  `LXC-03` (ArgoCD deaktiviert) und `LXC-04` (Public-Default-Config) ergänzt.

## Was schiefging / Erkenntnisse

- **Privilegierter LXC ist ein bewusster Kompromiss**: Ohne `UNPRIVILEGED=0`
  läuft k3s laut Doku nicht sauber; mit `0` verliert der Container wichtige
  Isolation. Deshalb wurde in `74d2381` zunächst ein harter Abbruch mit
  Env-Variable eingebaut, in `08d03c2` dann der interaktive Prompt plus
  `--yes` für Automatisierung. Die Variable heißt absichtlich
  `I_DONT_CARE_PRIVILEGED_CONTAINERS_ARE_INSECURE`.
- **k3s braucht LXC-Anpassungen**: AppArmor entschärfen, Device-Zugriff
  erlauben, keine Capabilities droppen, `/proc` und `/sys` read-write mounten.
  Zusätzlich fehlt in LXC `/dev/kmsg`; das Script legt in `/etc/rc.local` einen
  Symlink auf `/dev/console` an und setzt `mount --make-rshared /`, damit
  Bind-Mounts vom Host in den Container propagiert werden.
- **Data-Mount-Preflight hat eine Geschichte**: Früher wurde ein
  Platzhalter-Verzeichnis per fstab-Bind-Mount eingebunden, damit
  `lxc.hook.pre-start` immer eine Datei findet. In `d2ac340`/`52b7801` wurde
  das als nutzlos entfernt: Ist das dmcrypt-Volume nicht gemountet, hilft der
  Platzhalter nicht. Jetzt zeigt der Hook direkt auf eine ausführbare Datei
  auf dem Daten-Volume (z. B. `<host-path>/.mounted`); fehlt sie, schlägt der
  Hook fehl und der Container startet nicht. Das Script legt die Datei nicht
  selbst an – sie muss auf dem Volume existieren.
- **Preflight/mp0 werden vor der Idempotenz-Prüfung ergänzt** (`74d2381`),
  damit bestehende Container mit bereits gepatchter Nesting-Config trotzdem
  Mount und Hook erhalten. Die Prüfung sucht allerdings nur nach der
  Existenz von `lxc.hook.pre-start` bzw. `^mp0:`, nicht nach dem Wert.
- **Idempotenz ist nur teilweise streng**:
  - Ein normaler Lauf startet mit `STEP=1`; `step0` läuft nur bei
    `--step 0` (oder `STEP<=0`). `provision/README.md` beschreibt aber
    „steps 0–13“ als Komplettlauf. Wer das Template nicht vorab geladen hat,
    muss `--step 0` verwenden.
  - `step1` bricht bei vorhandenem Container standardmäßig ab – kein
    idempotenter Skip, sondern eine bewusste Schutzabfrage
    (`IGNORE_EXISTING_CONTAINER=true` zum Fortfahren).
  - `step2_needed` prüft nur, ob
    `lxc.apparmor.profile: unconfined` vorhanden ist. Fehlen andere Zeilen
    oder wurde nur ein Teil manuell gesetzt, wird der Rest übersprungen.
  - `step3_needed` prüft `/etc/rc.local` samt `kmsg`; existiert das, wird der
    ganze Schritt inklusive Paket-Installation und PS1 übersprungen.
  - `step8_needed` vergleicht nur den Service-Typ (`spec.type`), nicht die
    konfigurierte NodePort-Nummer. Steht der Service schon auf `NodePort`, wird
    ein abweichender Port nicht korrigiert.
- **`K3S_VERSION` ist toter Config-Parameter**: `default-lxc.conf`,
  `example.conf` und die private Config führen `K3S_VERSION`, und
  `doc/lxc-k3s.md` empfiehlt Pinning per `INSTALL_K3S_VERSION`. In
  `provision-pve-lxc.sh` (und in der Historie des Scripts) wird weder
  `K3S_VERSION` noch `INSTALL_K3S_VERSION` verwendet; k3s wird immer per
  `get.k3s.io` ohne Versionsangabe installiert.
- **Snapshots und Bind-Mounts**: Laut `doc/lxc-k3s.md` verhindert ein
  bind-gemountetes `mp0` LXC-Snapshots; nur Volume-backed Mountpoints seien
  snapshot-fähig. Empfehlung dort: `vzdump` nutzen oder Daten in einem Volume
  halten. Das Script prüft diese Einschränkung nicht.
- **Zwei Scripts im Baum**: `provision-cluster.sh` ist das alte deutsche
  Script aus der Frühphase (`52b7801`, Blob `22f4ffa`) und blieb über die
  Branch-/Merge-Historie neben dem umbenannten Nachfolger erhalten; auf
  `dev-old-01` wurde es durch `f8ce2ed` erneut eingebracht. Es hat deutsche
  Meldungen und keine `--yes`/`ARGOCD_ENABLED`-Logik.
  `provision/README.md` listet nur `provision-pve-lxc.sh`.

## Evidenz (Commits/Dateien)

**Dateien**

- `doc/lxc-k3s.md` – manuelle Anleitung, Privileged-Prompt, Preflight,
  Snapshot-Hinweis, Pinning-Hinweis zu `INSTALL_K3S_VERSION`.
- `provision/provision-pve-lxc.sh` – aktives LXC-Script inkl.
  Sicherheitsabfrage, Schritte 0–13, Idempotenz-Checks.
- `provision/provision-cluster.sh` – Alt-Script aus der Frühphase.
- `provision/README.md`, `provision/default-lxc.conf`, `provision/example.conf`
  – Nutzung und öffentliche Beispiel-Configs.
- `doc/feature-tests.md` – Abschnitt 9 „LXC Provisioning“, `LXC-01`–`LXC-04`
  alle `UNTESTED` (Stand des Arbeitsbaums).

**Commits**

- `d2ac340` – fügt `provision/provision-cluster.sh` hinzu; ersetzt in
  `doc/lxc-k3s.md` den alten fstab-Platzhalter-Bind-Mount durch direkten
  Data-Mount-Preflight.
- `0183184` – setzt das Executable-Bit für das Script.
- `74d2381` – „working provisioning via bash“: Schritte 10–13 aufgeteilt,
  `pct_exec` mit explizitem `HOME=/root`/`PATH`, Sicherheitsabbruch,
  `IGNORE_EXISTING_CONTAINER`, optionales `APT_UPGRADE`, Mount/Preflight in
  Schritt 2.
- `52b7801` – Provisioning-Doku/Configs nachgezogen.
- `7cc4b3d` – Rename `provision-cluster.sh` → `provision-pve-lxc.sh`.
- `b3df8a9` – englische Überarbeitung der Doku/Scripts.
- `08d03c2` – öffentliche Beispiele (`default-lxc.conf`), `--yes` und
  interaktiver Prompt, `ARGOCD_ENABLED`-Steuerung, `LXC-01`–`LXC-04` in
  `doc/feature-tests.md`.
- `6fb81ac` – ArgoCD-Chart-Version als Default `10.11.6`, weitere
  Doku-Klarstellungen.
- `f8ce2ed` – fügt `provision-cluster.sh` auf `dev-old-01` erneut hinzu (Altstand).

## Öffentliche Evidenz (GitHub)

Öffentlicher Stand `9924bea` (2026-11-03):
- `a06bf16` (2026-07-24) fügte `provision/provision-pve-lxc.sh`, `provision/example.conf`, `provision/README.md`, `doc/lxc-k3s.md` und das Uptime-Kuma-/ArgoCD-Grundgerüst hinzu.
- `9924bea` (2026-11-03) ergänzte `provision/default-lxc.conf`, `--yes`/`ARGOCD_ENABLED` im Script und die Tests `LXC-01`–`LXC-04` in `doc/feature-tests.md`.
- Die oben genannten privaten Commits sind Entwicklungsherkunft; `provision/provision-cluster.sh` ist nicht Teil des öffentlichen Exports.

## Offene Fragen / noch zu verifizieren

- **Idempotenz**: Welche Schritte wurden real mehrfach ausgeführt und
  geprüft? Insbesondere: teilweise konfigurierte `lxc.conf`, abweichender
  NodePort bei bereits gesetztem `Service.type=NodePort`, erneuter Lauf nach
  `--step N`.
- **Schritt 0**: Soll ein Komplettlauf das Template automatisch laden? Aktuell
  passiert das nur mit `--step 0`, während README und `--list` einen Lauf
  „steps 0–13“ suggerieren.
- **`K3S_VERSION`**: Ist das Pinning geplant (z. B. `INSTALL_K3S_VERSION`
  durchreichen), oder soll die Variable aus den Configs entfernt werden?
- **Snapshot-Einschränkung** bei `mp0`-Bind-Mount: Ist das Verhalten auf dem
  Ziel-PVE verifiziert oder nur dokumentiert? Gibt es einen Test dafür?
- **Feature-Tests**: `LXC-01`–`LXC-04` sind `UNTESTED`. Damit ist nicht
  belegt, dass der öffentliche Default-Lauf mit aktuellen Scripts/Configs
  zuverlässig durchläuft.
- **Alt-Script `provision-cluster.sh`**: Soll es als Legacy erhalten bleiben,
  gelöscht oder in der Doku als veraltet markiert werden? Es könnte leicht mit
  dem aktiven `provision-pve-lxc.sh` verwechselt werden.

## Interview-/Explain-back-Fragen

1. Warum wird ein privilegierter LXC verwendet, und wie wahrt das Script die
   Sicherheit? Was bedeutet `I_DONT_CARE_PRIVILEGED_CONTAINERS_ARE_INSECURE`?
2. Wofür werden `/dev/kmsg`-Symlink und `mount --make-rshared /` im Container
   gebraucht?
3. Wie funktioniert der Data-Mount-Preflight, und warum wurde die frühere
   fstab-Platzhalterlösung verworfen?
4. Was passiert, wenn das Daten-Volume nicht gemountet ist und
   `PREFLIGHT_CHECK_SCRIPT` gesetzt ist?
5. Nenne drei Stellen, an denen die Idempotenz-Prüfung des Scripts zu
   optimistisch ist.
6. Warum startet `./provision-pve-lxc.sh <config>` nicht mit Schritt 0, und wie
   startet man trotzdem beim Template-Download?
7. Was ist der Unterschied zwischen `provision-pve-lxc.sh` und
   `provision-cluster.sh` in der Historie und im aktuellen Baum?
