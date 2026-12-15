---
id: LL-002
title: VM/kubeadm + Cloud-init – Proxmox-Fallen
status: approved
tags:
  - provisioning
  - proxmox
  - vm
  - kubeadm
  - cloud-init
evidence:
  - file: provision/pve/k8s-vm/HANDOFF.md
  - file: provision/pve/k8s-vm/README.md
  - file: provision/pve/k8s-vm/k8s-cloud-init.yaml
  - file: provision/pve/k8s-vm/create-k8s-vm.sh
  - file: provision/pve/k8s-vm/default.conf
  - file: provision/pve/k8s-vm/default-argocd.conf
  - file: provision/pve/k8s-vm/default-fast.conf
  - file: provision/pve/k8s-vm/default-calico.conf
  - file: provision/pve/k8s-vm/debug.conf
  - file: doc/feature-tests.md
---

# LL-002 – VM/kubeadm + Cloud-init

**Status:** approved

## Kurzfassung
Anmerkung: das Skript läuft mit PVE9 sauber durch, die Designentscheidungen wurden auf der Feature-Basis von VPE8 getroffen, welches Einschränkungen bezüglich CLoud-Init und Vendor-Data-Skript hatte, insbesondere konnte die Proxmox webui nur einen kleines Featureset abbilden. Es ist möglich dass das Provision-Skript heute anders designt würde.
- `provision/pve/k8s-vm/create-k8s-vm.sh` erzeugt auf dem PVE-Host eine
  Ubuntu-26.04-VM, importiert das Cloud-Image und übergibt ein
  Cloud-init-**Vendor-Data**-Template (`k8s-cloud-init.yaml`), das per
  `kubeadm` einen Single-Node-Cluster installiert (Flannel oder Calico,
  Helm, optional ArgoCD + Gateway API).
- Die teuersten Fallen: `qm disk import` liefert je nach Storage-Typ
  unterschiedliche Volume-Pfade; `--cicustom user=` überschreibt die
  generierte User-Data und ignoriert `--sshkeys` (deshalb `vendor=`); SSH-Keys
  dürfen keine Kommentare enthalten; mehrere Nameserver müssen gequotet sein;
  `kubectl` in `runcmd` braucht ein explizites `KUBECONFIG`, sonst fällt es auf
  `localhost:8080` zurück.
- Weitere Punkte: `--ciuser root` + `disable_root: false`, Paketname
  `bind9-dnsutils` statt `dnsutils` auf Ubuntu 26.04, Trennung von
  Proxmox-`--ciupgrade 0` und Cloud-init-`PACKAGE_UPGRADE`, Reboot per
  `power_state` nach dem Vendor-Data-Lauf.
- Die Doku ist stellenweise weiter als das Script: Das in `HANDOFF.md`
  genannte SSH-Drop-in `/etc/ssh/sshd_config.d/60-root-login.conf`
  (`PermitRootLogin yes`) steht nur auskommentiert im Debug-Template, nicht im
  produktiven `k8s-cloud-init.yaml`. `HANDOFF.md` ist als historisch markiert;
  die VM-Tests `VM-01`–`VM-05` in `doc/feature-tests.md` sind alle
  `UNTESTED`.

## Ausgangslage

- Ziel: ein vollständiges Upstream-Kubernetes (kubeadm) auf einer Proxmox-VM
  mit statischer IP und SSH-Root-Login – als Gegenstück zum LXC/k3s-Pfad.
- Erster Entwurf und Lessons Learned entstanden rund um `2864860`/`619e2a2`
  („PVE VM provisioning for vanilla Kubernetes on Ubuntu 26.04“). Die
  öffentlichen Configs wurden später ergänzt (`3cb441e`, `08d03c2`,
  `46896f4`); Calico kam in `1841c87` dazu.
- Konfiguration per Shell-Config (`source "$CONFIG"`). Pflichtvariablen werden
  im Script geprüft (`VMID`, `VM_NAME`, `MEMORY`, `CORES`, `CPU`, `STORAGE`,
  `DISK_SIZE`, `CLOUD_IMAGE_URL`, `CLOUD_IMAGE_PATH`, `SSH_KEY_PATH`,
  `IP_ADDRESS`, `GATEWAY`, `DNS_SERVER`, `POD_NETWORK_CIDR`).
- Mitgelieferte Configs:
  - `default.conf`: Minimales Vanilla-Kubernetes mit Flannel, 2 GB RAM,
    `local-lvm`, 20G Disk, Kubernetes `1.36`, `CIUSER="root"`,
    `CIUPGRADE=0`, `K8S_CONVENIENCE=true`, `PROVISION_STATUS=true`.
  - `default-calico.conf`: wie `default.conf`, aber `CNI=calico`,
    `CALICO_VERSION="v3.33.0"`, 3 GB RAM.
  - `default-argocd.conf`: 3 GB RAM, `ARGOCD_ENABLED=true`, ArgoCD-Setup vom
    öffentlichen GitHub-Repo per anonymem HTTPS (kein Deploy Key),
    `GATEWAY_ENABLED=true`; `ARGOCD_ROOT_APP_PATH="argocd/k8s-lain"`.
  - `default-fast.conf`: inkludiert `default-argocd.conf` und setzt nur
    `PACKAGE_UPGRADE=false`.
  - `debug.conf`: minimale Cloud-init-Test-VM ohne Kubernetes,
    `CIUPGRADE=0`, `CIUSER="root"`, eigenes `debug-cloud-init.yaml`.
  - Private Configs (z. B. `lain.conf`) gehören nicht zu den öffentlichen
    Beispiel-Configs und werden hier nicht zitiert.
- Die Modularität erweiterte das configfile und Provisioning-Skript, um weiterhin sowohl Bare Vanilla Kubernetes als auch ein mit CNI, Helm, Kustomize und ggf. GitOps, also Turnkey-Ready Cluster mit einem Rutsch einzurichten.
- Eine Trennung von Provisioning und Config Management ist durch die überschaubare Größe und den Schwerpunkt auf Kubernetes nur sehr bedingt gegeben. Dennoch wurde Wert darauf gelegt, dass eine example.config auch für Dritte relativ Turnkey-Ready nutzbar ist, um einen Kubernetes Node auf verschiedenen Proxmox Infrastrukturen bereitzustellen.

## Was wir gebaut/gemacht haben

- **Host-Script** `create-k8s-vm.sh`:
  - Lädt Config, validiert Pflichtvariablen und setzt Defaults
    (`K8S_VERSION=1.36`, `PACKAGE_UPGRADE=true`, `CNI=flannel`,
    `CALICO_VERSION=v3.33.0`, `K8S_CONVENIENCE=false`,
    `PROVISION_STATUS=false`, `PROVISION_ROLE=k8s-vm`, `ARGOCD_*`,
    `GATEWAY_ENABLED=false`).
  - Validiert `CNI` (`flannel|calico`), `PACKAGE_UPGRADE`,
    `K8S_CONVENIENCE`, `PROVISION_STATUS`, `ARGOCD_ENABLED`,
    `GATEWAY_ENABLED`. Bei `GATEWAY_ENABLED=false` wird
    `ARGOCD_DIRECTORY_EXCLUDE="gateway/*"` gesetzt, sonst `__none__`.
  - ArgoCD-Repo: `ssh://` verlangt einen privaten Key (`ARGOCD_REPO_KEY`,
    Default `/root/.ssh/argocd`), bettet ihn base64-ein und ermittelt Host/Port
    für `ssh-keyscan`; `https://` lässt den Key leer (anonymer Public-Repo-Zugriff).
  - Sammelt Provisioning-Metadaten (Startzeit, Git-Infos, SHA256-Hashes von
    Script/Config/Template) für `/var/lib/provisioning/start.env`.
  - Lädt das Cloud-Image nur herunter, wenn `CLOUD_IMAGE_PATH` fehlt
    (kein Überschreiben).
  - `qm create` (VMID, Name, Memory, Cores, CPU, `virtio`, `vmbr0`,
    `virtio-scsi-single`, QEMU-Agent, `ostype l26`), dann
    `qm disk import`, Ermittlung des importierten Disk-Pfads über
    `unused0` aus `qm config`, `qm set --scsi0 ... --boot order=scsi0` mit
    Fallback auf `$STORAGE:vm-$VMID-disk-0`, Cloud-init-Drive (`ide2`),
    serielle Konsole, `qm resize`.
  - Rendert `k8s-cloud-init.yaml` per `sed` (mit Escaping für `&`, `|`, `\`)
    nach `/var/lib/vz/snippets/<template>` – inklusive aller Variablen,
    Git-/Hash-Metadaten und optionalem ArgoCD-Key (base64).
  - Setzt Cloud-init: `--cicustom "vendor=local:snippets/<template>"`,
    bereinigte SSH-Key-Datei per `--sshkeys`, `--ipconfig0`,
    `--nameserver "$DNS_SERVER"`, optional `--ciuser "$CIUSER"`, optional
    `--ciupgrade 0` bei `CIUPGRADE=0`, danach `qm start`.
- **Vendor-Data** `k8s-cloud-init.yaml`:
  - System: Hostname, Locale, Zeitzone, `ssh_pwauth: true`,
    `disable_root: false`; `bootcmd` legt `/var/lib/provisioning` und
    `/etc/argocd` an.
  - `write_files`: sysctl (`bridge-nf-call-*`, `ip_forward`), Kernel-Module
    (`overlay`, `br_netfilter`), Kubelet-Config mit `cgroupDriver: systemd`,
    Calico-Installation (Tigera-Operator, VXLAN, `natOutgoing: Enabled`,
    `POD_NETWORK_CIDR`), Provisioning-Status-Helfer, ArgoCD-Repo-Key und
    Root-App.
  - `packages`: u. a. `containerd`, `curl`, `gpg`, `jq`, `yq`,
    `net-tools`, `iputils-ping`, `bind9-dnsutils`.
  - `runcmd`: Swap aus, Module laden, sysctl, containerd-Config auf
    `SystemdCgroup = true`, CRI-Plugin sicherstellen, nerdctl `2.0.0`
    installieren, Kubernetes-APT-Repo für `v${K8S_VERSION}` einrichten,
    `kubelet kubeadm kubectl` installieren und per `apt-mark hold` pinnen,
    `kubeadm init` mit Pod-CIDR und API-Advertise-IP, danach Kubeconfig für
    root und **explizites** `export KUBECONFIG=/etc/kubernetes/admin.conf`.
  - CNI: Flannel per Manifest oder Calico per Tigera-Operator; Control-Plane-
    Taint entfernen; Helm per `get-helm-3`; optional ArgoCD (gepinntes Chart
    `10.11.6`, ohne `--wait`, danach Rollout-/Pod-Readiness, Repo-Secret,
    Root-App); optional Gateway API; optional `K8S_CONVENIENCE`; Reboot per
    `power_state` (`condition: test -f /var/lib/cloud/instance/boot-finished`).

## Was schiefging / Erkenntnisse

1. **`qm disk import` ist storage-abhängig („#1 Pitfall“ in `HANDOFF.md`).**
   Die Syntax des importierten Volume ist nicht einheitlich - je nach Storage-Art:
   LVM(`local-lvm`)-Format `<storage>:vm-<VMID>-disk-0`, ZFS-Format
   `<pool>:<VMID>/vm-<VMID>-disk-0.raw`, Directory-Format
   `<storage>:<VMID>/vm-<VMID>-disk-0.qcow2`. Lösung: Pfad nach dem Import
   aus `qm config` (`unused0`) auslesen und per `qm set --scsi0` zuweisen.
   Das Script macht das mit Fallback. **Achtung:** Im aktuellen Script stehen
   noch Debug-/Altzeilen, u. a. ein `qm set ... --scsi0 "$DISK_PATH"` bevor
   `DISK_PATH` überhaupt ermittelt wurde, sowie mehrere doppelte `qm set`-
   Aufrufe. Ob das Script in genau diesem Stand auf allen Storage-Typen
   durchläuft, ist nicht durch einen aktuellen Test belegt (`HANDOFF.md` ist
   historisch, `VM-01`–`VM-05` sind `UNTESTED`).
2. **`--cicustom vendor=` statt `user=`.** `user=` ersetzt die von Proxmox
   generierte User-Data komplett; `--sshkeys` wird dann ignoriert. `vendor=`
   ergänzt die generierte User-Data, sodass Hostname, User und SSH-Keys aus
   `--sshkeys` erhalten bleiben. Commits `a368c06` und Squash `2864860`;
   aktuelles Script nutzt `vendor=` und dokumentiert den Grund im Kommentar.
3. **SSH-Keys nicht ins YAML, sondern per `--sshkeys`.** Proxmox generiert
   daraus die passende User-Data. Kommentarzeilen mit `#` und Inline-Kommentare
   nach ` #` müssen vorher entfernt werden, sonst lehnt Proxmox die Datei ab.
   Das Script filtert in eine temporäre Datei (`ab0067f`, `555f6f9`). Hintergrund: die bei mehreren Keys benötigten EOLs invalidieren den gesamten Eintrag.
4. **`--ciuser root` plus `disable_root: false`.** Standardmäßig legt Proxmox
   einen `ubuntu`-User an; `--ciuser root` ordnet die SSH-Keys direkt root zu
   (`20479a7`). Der aktive `users:`-Block im YAML wurde entfernt, weil die
   User-Verwaltung über `--ciuser` läuft (`084c1da`); im Template stehen
   `ssh_pwauth: true` und `disable_root: false`. `HANDOFF.md` nennt zusätzlich
   ein sshd-Drop-in `/etc/ssh/sshd_config.d/60-root-login.conf` mit
   `PermitRootLogin yes` – dieses Drop-in ist im aktuellen
   `k8s-cloud-init.yaml` **nicht** enthalten, sondern nur auskommentiert im
   `debug-cloud-init.yaml` und in der Doku. Ob Root-Login ohne das Drop-in
   zuverlässig funktioniert, ist offen (HANDOFF behauptet „SSH root login
   works“).
5. **Mehrere Nameserver müssen gequotet werden.** `qm set --nameserver` mit
   leerzeichengetrennten Servern funktioniert nur als ein Argument
   (`--nameserver "<dns1> <dns2>"`); ohne Quotes meldet `qm` „too many
   arguments“ (`555f6f9`). Das Script quotet `$DNS_SERVER`; die Configs
   dokumentieren Space-separated Werte.
6. **DNS unter Ubuntu 26.04.** `127.0.0.53` in `/etc/resolv.conf` ist der
   normale systemd-resolved-Stub; echte Nameserver kommen über
   Netplan/systemd-networkd bzw. Cloud-init (`--nameserver`). Kein Fehler –
   laut `HANDOFF.md` nur eine häufige Fehlinterpretation.
7. **`kubectl` in `runcmd` braucht explizites `KUBECONFIG` (kritischer Bug).**
   In der Cloud-init-`runcmd`-Umgebung ist `$HOME` nicht `/root`; `kubectl`
   suchte daher am falschen Ort und fiel auf `http://localhost:8080` zurück.
   Symptom: `Couldn't get current server API group list` /
   `dial tcp [::1]:8080: connection refused`; Flannel wurde nicht angewendet,
   der Node blieb `NotReady`, und der `control-plane`-Taint wurde wegen
   `|| true` stillschweigend nicht entfernt. Fix in `b95c2e9`/`78a1d93`:
   `cp -f` statt `cp -i`, `chown root:root`, und
   `export KUBECONFIG=/etc/kubernetes/admin.conf` für alle folgenden Befehle.
   Die Regressionstests `VM-02`/`VM-03` sind weiterhin `UNTESTED`.
8. **Paketname auf Ubuntu 26.04 geändert:** `dnsutils` existiert nicht mehr,
   stattdessen `bind9-dnsutils` (`17e724b`/`78a1d93`). Ein fehlerhafter
   `packages`-Eintrag ließ das `packages`-Modul fehlschlagen, brach aber
   `runcmd` nicht ab (kubeadm lief trotzdem) – die beiden Probleme waren
   unabhängig (`HANDOFF.md` #10). Im aktuellen Template steht
   `bind9-dnsutils`.
9. **Zwei Upgrade-Schalter mit unterschiedlicher Ebene.** `HANDOFF.md` #7
   bezeichnet `--ciupgrade 0` als stärker als `package_upgrade: false`.
   Später wurde das aufgeteilt: `CIUPGRADE=0` schaltet die Proxmox-seitige
   Upgrade-Funktion ab, `PACKAGE_UPGRADE` wird als
   `package_upgrade: ${PACKAGE_UPGRADE}` ins Vendor-Data eingesetzt
   (`6bee614`, `46896f4`). `default.conf` setzt `CIUPGRADE=0` und
   `PACKAGE_UPGRADE=true`; `default-fast.conf` überschreibt nur
   `PACKAGE_UPGRADE=false`. Der Test `PROV-06` dafür ist `UNTESTED`.
10. **Reboot nach Vendor-Data.** `power_state: mode: reboot` wurde in
    `bba68af`/`78a1d93` ergänzt, damit Kernel-/systemd-Änderungen sauber
    greifen. Bedingung ist eine vorhandene
    `/var/lib/cloud/instance/boot-finished`-Datei.
11. **Funktionsumfang der öffentlichen Configs** (Code + Doku, aber nicht
    vollständig getestet): ArgoCD-Chart `10.11.6`/ArgoCD 3.5.6, NodePorts
    `30444` (HTTPS) und `30081` (HTTP), kein `--wait` beim Helm-Release,
    stattdessen Rollout-Warten und `done` nur bei `argocd-server` und
    `argocd-application-controller` Ready (`6bee614`, `46896f4`). Calico
    `v3.33.0` per Tigera-Operator, VXLAN, NetworkPolicy-Fähigkeit (`1841c87`);
    Gateway API/NGINX Gateway Fabric optional über `GATEWAY_ENABLED`.
    Feature-Tests: `VM-01`–`VM-05`, `GITOPS-02/03`, `ARGO-01`–`ARGO-05`,
    `NGF-01`–`NGF-06` sind `UNTESTED`; `HELM-01` sowie einige
    Convenience-Tests (`CONV-01/03/04`) sind als `PASS` eingetragen.
12. **Doku vs. Script:** `HANDOFF.md` ist ausdrücklich historisch und
    behauptet „FUNCTIONAL (but needs optimization)“ für LVM und ZFS; die
    `NEXT STEPS` fordern aber ausdrücklich Neu-Provisionierung und Prüfung von
    `Ready`, Flannel und Taint. Das sshd-Drop-in aus Punkt 4 ist nur
    dokumentiert. Die `--only-generate-userdata`-Option aus älteren
    HANDOFF-Ständen existiert im aktuellen Script nicht mehr.
13. **Storage-Typ und Disk-Format bestimmen Snapshots und Thin-Provisioning.**
    Eine `raw`-Datei auf `dir`-Storage erlaubt keine VM-Snapshots („The current
    guest configuration does not support taking new snapshots“); `zfspool`
    liefert thin zvols und native Snapshots. Details, ZFS-Begriffe und die
    Provisionierungs-Messwerte stehen in **LL-013**.

## Evidenz (Commits/Dateien)

**Dateien**

- `provision/pve/k8s-vm/HANDOFF.md` – historische Lessons Learned (#1–#10),
  Symptome des `KUBECONFIG`-Bugs, bekannte offene Punkte.
- `provision/pve/k8s-vm/README.md` – aktuelle Nutzung, Variablen, Snapshots,
  Provisioning-Status, ArgoCD-Bootstrap, Calico, Gateway, Cloud-init-Ablauf.
- `provision/pve/k8s-vm/create-k8s-vm.sh` – Host-Script inkl. Disk-Import,
  Vendor-Data-Rendering, SSH-Key-Bereinigung, ArgoCD-Key-Handling.
- `provision/pve/k8s-vm/k8s-cloud-init.yaml` – Vendor-Data mit Paketen,
  kubeadm, CNI, Helm, ArgoCD, Status-Helfern.
- `provision/pve/k8s-vm/default*.conf`, `debug.conf` – öffentliche Configs.
- `doc/feature-tests.md` – Abschnitte 1–8 (VM, Helm, Convenience, GitOps,
  ArgoCD, Gateway); Status siehe oben.

**Commits**

- `2864860` – Squash: erste VM-Provisionierung, Lessons Learned, `vendor=` +
  `--sshkeys`, Debug-Configs, Disk-Import-Debug.
- `a368c06`, `ab0067f`, `555f6f9`, `20479a7`, `084c1da`, `36c63ce` –
  Vendor-vs-User-Data, SSH-Key-Bereinigung, Nameserver-Quoting, `--ciuser root`,
  `users:`-Block entfernt, `--ciupgrade 0`.
- `4fc7ce4`, `0b7d8b9`, `94eaefa`, `b56c2f7` – Iterationen für
  storage-unterschiedliches `qm disk import`.
- `17e724b` – `bind9-dnsutils` statt `dnsutils`.
- `b95c2e9` – `KUBECONFIG`/`cp -f`-Fix und Handoff-Update.
- `bba68af` – Reboot per `power_state` nach Vendor-Data.
- `78a1d93`, `619e2a2` – Squash-/Sammelcommits mit Lessons Learned und
  VM-Provisionierung.
- `9577f4e` – Provisioning-Status, Feature-Tests, Helm, ArgoCD,
  `K8S_CONVENIENCE`, Kubernetes auf 1.36 heruntergestuft.
- `6bee614` – ArgoCD-Timing/Readiness, 3 GB RAM, `PACKAGE_UPGRADE`-Toggle,
  `default-fast`/`lain-fast`.
- `3cb441e`, `08d03c2`, `46896f4` – öffentliche Configs/Beispiele inkl.
  ArgoCD per HTTPS ohne Deploy Key.
- `1841c87` – Calico-Support (`CNI=calico`, `default-calico.conf`).
- `6fb81ac` – Doku/Beispiele bereinigt, HANDOFF als historisch markiert.

## Öffentliche Evidenz (GitHub)

- `e496a18` (2026-09-18) fügte den VM-Pfad hinzu: `provision/pve/k8s-vm/create-k8s-vm.sh`, `k8s-cloud-init.yaml`, `default.conf`, `debug.conf`, `debug-cloud-init.yaml`, `HANDOFF.md`, `README.md`.
- `427b135` („clean up“, 2026-11-03) ist nach der History-Bereinigung am 2026-12-15 ein leerer Commit; die früher mitgeführte private `lain.conf` ist aus der gesamten öffentlichen Historie entfernt.
- `5afdaca` (2026-11-03) ergänzte Helm/ArgoCD/Gateway, `default-argocd.conf`, `default-fast.conf` und die VM-/ARGO-/NGF-/PROV-Tests.
- Nicht im öffentlichen Stand `9924bea`: Calico (`default-calico.conf`, `VM-05`) und die späteren ZFS-/Snapshot-Ergänzungen. Die oben genannten privaten Commits sind Herkunftsnachweise.

## Offene Fragen / noch zu verifizieren

- **Aktueller Script-Stand:** Läuft `create-k8s-vm.sh` mit den beschriebenen
  Debug-/Altzeilen (v. a. `qm set ... --scsi0 "$DISK_PATH"` vor der
  Pfadermittlung) heute noch fehlerfrei durch? Wurde es nach den
  Public-Example-Umbauten (`46896f4`) auf LVM **und** ZFS erneut getestet?
- **Root-Login:** Reicht `--ciuser root` + `disable_root: false` auf Ubuntu
  26.04 ohne `/etc/ssh/sshd_config.d/60-root-login.conf` mit
  `PermitRootLogin yes`? Warum nennt HANDOFF #6 das Drop-in, das Template
  enthält es aber nicht?
- **VM-Feature-Tests:** `VM-01`–`VM-05` sind alle `UNTESTED`. Sind nach den
  Änderungen (Kubernetes 1.36, Calico, ArgoCD, Gateway, Status-Helfer)
  `cloud-init status`, Node `Ready`, kein `localhost:8080`, CNI und
  Taint-Entfernung real verifiziert?
- **Calico:** Funktionieren Installation, `calico-node`-Readiness und
  NetworkPolicy-Durchsetzung auf dem Ziel-Setup (`VM-05` ist `UNTESTED`)?
- **ArgoCD/Gateway:** Funktionieren Repo-Secret, Root-App-Sync, NodePorts
  und Gateway API/NGINX Gateway Fabric (`ARGO-*`, `GITOPS-*`, `NGF-*` sind
  `UNTESTED`)?
- **`done`-Marker:** Wird `provision-stage done` nur bei gesundem API-Server,
  Helm, ggf. Calico und ArgoCD-Ready geschrieben – und bleibt der Status bei
  Timeouts realistically „running“? Siehe LL-003 (dort alle `PROV-*`
  `UNTESTED`).
- **Disk-Import-Fallback:** Ist `$STORAGE:vm-$VMID-disk-0` als Fallback für
  alle Storage-Typen korrekt, oder nur für LVM? Laut HANDOFF unterscheiden
  sich ZFS-/Directory-Pfade.
- **`default-fast.conf`:** Überspringt es die Apt-Upgrades im Gast wirklich
  (`PROV-06` `UNTESTED`)?

## Interview-/Explain-back-Fragen

1. Warum nutzt das Script `--cicustom vendor=` statt `user=`, und was passiert
   mit `--sshkeys` jeweils?
2. Warum müssen Kommentare aus der SSH-Key-Datei entfernt werden, und wie
   erfolgt die Bereinigung im Script?
3. Warum ist `--ciuser root` plus `disable_root: false` nötig, und welche
   Doku-Lücke gibt es beim sshd-Drop-in?
4. Wie ermittelt das Script den Disk-Pfad nach `qm disk import`, und warum
   reicht ein festes Pfadformat nicht?
5. Welches Symptom tritt auf, wenn `KUBECONFIG` in `runcmd` fehlt? Erkläre
   die Kette bis `NotReady` und stehengebliebenem Taint.
6. Was ist der Unterschied zwischen `CIUPGRADE=0` und
   `PACKAGE_UPGRADE=false`?
7. Warum ist `bind9-dnsutils` statt `dnsutils` nötig, und warum lief kubeadm
   trotzdem weiter, als das Paket fehlschlug?
8. Welche Teile von `HANDOFF.md` sind umgesetzt, welche nur dokumentiert, und
   welche sind laut `feature-tests.md` noch ungetestet?
