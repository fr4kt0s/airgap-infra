# Proxmox VE im Air-gapped-Netz einführen

Stand: 29.11.2026 · Englisches Original: [`proxmox-airgap-rollout-en.md`](proxmox-airgap-rollout-en.md) · Begleitanleitung: [FreeIPA-Einführung](freeipa-einfuehrung-airgap.md)

Diese Anleitung baut einen Proxmox-VE-9.2-Cluster aus drei Knoten mit Ceph als Hauptspeicher, einem iSCSI-SAN (Multipath) als zweiter VM-Stufe und einem Proxmox Backup Server, dessen Datastore im selben SAN liegt, dazu eine Offline-Kopie der Backups. Alle Pakete kommen aus einem internen Mirror, der über die Schleuse befüllt wird; die Benutzer kommen aus FreeIPA.

## Getroffene Entscheidungen

| Thema | Entscheidung | Folge im Alltag |
| --- | --- | --- |
| Hauptspeicher | Ceph hyperkonvergent auf allen drei Knoten | Gemeinsamer Speicher für Live-Migration und HA; braucht ein eigenes 25-GbE-Speichernetz und ≥ 4 Datenplatten pro Knoten |
| Zweite VM-Stufe | iSCSI-SAN, zwei Pfade mit dm-multipath, Shared LVM (thick) | Große oder Massen-VMs; kein Thin Provisioning und keine Storage-Snapshots auf dieser Stufe (siehe Schritt 7) |
| Backup-Speicher | PBS-Datastore auf einer SAN-LUN (Multipath) | Backups teilen sich das SAN mit der zweiten VM-Stufe, deshalb ist eine Offline-Kopie Pflicht |
| Boot-Platten | ZFS-RAID1 auf zwei gespiegelten SSDs | Eine Boot-Platte darf ohne Ausfall wegfallen |
| Repository | Proxmox No-Subscription, gespiegelt mit proxmox-offline-mirror | Kein Herstellersupport; Pakete sind weniger getestet, deshalb geht jeder Stand zuerst auf einen Knoten („testing“) |
| Host-Härtung | Proxmox-Standard plus gezielte Härtung (SSH, Firewall, Zugang, Logging) | Kein CIS-Abgleich; akzeptierte Risiken stehen am Ende |
| Verschlüsselung der Host-Platten | Keine | Neustarts ohne Eingriff; ruhende Daten schützen physische Sicherheit und verschlüsselte Backups |
| Secure Boot | Auf allen Knoten und dem PBS aktiv | Nur signierte Kernel starten; Kernelmodule von Drittanbietern müssen signiert sein |
| Anmeldung | LDAP-Realm gegen FreeIPA, WebAuthn für jedes Personenkonto, `root@pam` versiegelt | Ein FreeIPA-Ausfall sperrt LDAP-Logins, nicht aber laufende Gäste |
| Weboberfläche / API | Port 8006 nur aus dem Management-VLAN | Admins arbeiten aus dem Management-VLAN oder über einen Jump-Host |
| Backup-Verschlüsselung | Clientseitig auf PVE, Schlüssel ausgedruckt und versiegelt | Schlüssel verloren heißt: Backups nicht wiederherstellbar |

Beispielwerte in dieser Anleitung:

| Element | Wert |
| --- | --- |
| Knoten | `pve1`, `pve2`, `pve3` (`.intern.example.de`), PBS `pbs1` |
| Management-VLAN (Admin-Zugriff, Knoten-IPs) | `10.10.0.0/24` – `pve1` .11, `pve2` .12, `pve3` .13, `pbs1` .21 |
| Corosync link0 / link1 | `10.30.0.0/24` / `10.31.0.0/24` (gleicher Hostteil wie im Management) |
| Ceph Public / Ceph Cluster | `10.40.0.0/24` / `10.41.0.0/24` |
| Migration | `10.42.0.0/24` |
| iSCSI-Pfad A / Pfad B | `10.60.0.0/24` / `10.61.0.0/24` (SAN-Portale jeweils `.250`) |
| Backup-Netz | `10.50.0.0/24` |
| Interner Mirror | `repo.intern.example.de` |
| FreeIPA | `ipa1`–`ipa3.ipa.intern.example.de` = `10.20.0.11`–`.13` (wie in der FreeIPA-Anleitung) |

## Schritt 1: Planung

Knotennamen und Corosync-IPs lassen sich nach dem Beitritt zum Cluster nicht mehr sicher ändern. Deshalb werden sie zuerst festgelegt und in FreeIPA-DNS und in `/etc/hosts` jedes Knotens eingetragen.

1. **Hardware pro Knoten:** 2 CPU-Sockel oder eine CPU mit vielen Kernen, RAM für die Gäste plus ca. 8 GB pro Ceph-OSD plus 8 GB für den Host, zwei SSDs für den Boot (ZFS-RAID1), mindestens vier Enterprise-NVMe/SSDs mit Stromausfallschutz für Ceph, zwei 25-GbE-Ports (Bond für Ceph/Migration), zwei eigene 1/10-GbE-Ports für Corosync, zwei Ports für iSCSI (einer pro Pfad), Ports für Management/VMs und ein Out-of-Band-Controller (IPMI/iDRAC/iLO).
2. **Namen und DNS:** A-Records für `pve1–3` und `pbs1` auf die Management-IPs in FreeIPA-DNS, PTR-Records in der Reverse-Zone. Der Cluster selbst darf nicht von DNS abhängen: alle Knotennamen kommen in `/etc/hosts` auf jedem Knoten.
3. **Zeit:** beide internen NTP-Quellen auf jedem Knoten und auf dem PBS. Ceph warnt ab 0,05 s Zeitabweichung.
4. **Out-of-Band-Management:** eigenes Netz, nicht in VM-Netze geroutet, eindeutige BMC-Passwörter versiegelt, BMC-Firmware aktuell.
5. **Abhängigkeit von FreeIPA:** FreeIPA läuft als VMs auf diesem Cluster. Proxmox muss ohne FreeIPA starten, Quorum bilden und Gäste betreiben können; nur LDAP-Logins und Zertifikatserneuerungen hängen davon ab.

**Netze**

| Netz | Subnetz / VLAN | Zweck | Physisch |
| --- | --- | --- | --- |
| Management | `10.10.0.0/24` | Knoten-IPs, Weboberfläche/API, SSH, LDAP/DNS/NTP zu FreeIPA, Monitoring | bond0 (2 × 10 GbE), VLAN 10 |
| Corosync link0 | `10.30.0.0/24` | Cluster-Kommunikation, geringe Latenz | eigene NIC eno3, kein Bond |
| Corosync link1 | `10.31.0.0/24` | Redundante Cluster-Kommunikation | eigene NIC eno4, anderer Switch |
| Ceph Public | `10.40.0.0/24` | Verkehr Client ↔ Monitor/OSD | bond1 (2 × 25 GbE, LACP), VLAN 40 |
| Ceph Cluster | `10.41.0.0/24` | OSD-Replikation | bond1, VLAN 41 |
| Migration | `10.42.0.0/24` | Live-Migration | bond1, VLAN 42 |
| iSCSI-Pfad A / B | `10.60.0.0/24` / `10.61.0.0/24` | SAN, ein Subnetz pro Pfad, kein Bond | ens1f0 / ens1f1 an getrennte Switches |
| Backup | `10.50.0.0/24` | Verkehr PVE → PBS | bond0, VLAN 50 |
| VM-Netze | VLANs 100–199 | Gastverkehr | bond0, VLAN-fähige Bridge `vmbr0` |
| Out-of-Band | separat | BMC-Zugriff | BMC-Port |

**Ports**

| Port | Protokoll | Von | Zweck |
| --- | --- | --- | --- |
| 8006 | TCP | Management-VLAN, andere Knoten | Weboberfläche, API, noVNC/xterm.js-Konsole |
| 22 | TCP | Management-VLAN, andere Knoten | SSH (Admins, Migrationstunnel, Cluster-Aufgaben) |
| 3128 | TCP | Management-VLAN | SPICE-Proxy (nur falls SPICE genutzt wird) |
| 5405–5412 | UDP | Corosync-Netze | Corosync |
| 5900–5999 | TCP | andere Knoten | VNC-Websocket zwischen Knoten |
| 60000–60050 | TCP | Migrationsnetz | Live-Migration (nur im unsicheren Modus; der sichere Modus tunnelt über SSH) |
| 3300, 6789 | TCP | Ceph Public | Ceph-Monitore |
| 6800–7568 | TCP | Ceph Public/Cluster | Ceph-OSDs, Manager |
| 3260 | TCP | Knoten, PBS → SAN | iSCSI |
| 8007 | TCP | Knoten (Backup-Netz), Management-VLAN | PBS-API und Backups |
| 80 | TCP | FreeIPA-Server | ACME-http-01-Prüfung (Schritt 8) |
| 6556 | TCP | Checkmk-Server | Checkmk-Agent |

## Schritt 2: Interner Paket-Mirror

Jedes Paket erreicht die Knoten über proxmox-offline-mirror (POM): außen spiegeln, auf ein Medium exportieren, innen als datierte Snapshots ausliefern. Für das Offline-Spiegeln von APT-Repositories ist kein Abo nötig; Offline-Abo-Schlüssel braucht das No-Subscription-Repository nicht.

**Zu spiegelnde Repositories (Basis Debian 13 „Trixie“)**

| Mirror-ID | Repository-Zeile |
| --- | --- |
| `debian-trixie` | `deb http://deb.debian.org/debian trixie main contrib non-free-firmware` |
| `debian-trixie-updates` | `deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware` |
| `debian-trixie-security` | `deb http://security.debian.org/debian-security trixie-security main contrib non-free-firmware` |
| `pve-trixie-no-subscription` | `deb http://download.proxmox.com/debian/pve trixie pve-no-subscription` |
| `pbs-trixie-no-subscription` | `deb http://download.proxmox.com/debian/pbs trixie pbs-no-subscription` |
| `ceph-tentacle-trixie` | `deb http://download.proxmox.com/debian/ceph-tentacle trixie no-subscription` |

Proxmox VE 9.2 basiert auf Debian 13.5 „Trixie“ mit Linux-Kernel 7.0; Ceph Tentacle 20.2.1 ist die neue Standardversion, Ceph Squid 19.2.3 bleibt als Option verfügbar.

1. **Außen (Internetseite):** eine kleine Debian-13-VM mit `proxmox-offline-mirror`. Den Assistenten `proxmox-offline-mirror setup` einmal pro Mirror ausführen; er schreibt `/etc/proxmox-offline-mirror.cfg` mit Einträgen wie:

    ```
    mirror: pve-trixie-no-subscription
        architectures amd64
        base-dir /var/lib/proxmox-offline-mirror/mirrors/
        ignore-errors false
        key-path /usr/share/keyrings/proxmox-archive-keyring.gpg
        repository deb http://download.proxmox.com/debian/pve trixie pve-no-subscription
        sync true
        verify true
    ```

    POM prüft bei jedem Snapshot die Repository-Signaturen gegen `key-path`. Für die Debian-Mirrors den Debian-Archiv-Schlüsselbund verwenden.
2. **Snapshots** aller Mirrors anlegen, dann ein Medium (USB-Platte) einrichten und synchronisieren:

    ```
    for m in debian-trixie debian-trixie-updates debian-trixie-security \
             pve-trixie-no-subscription pbs-trixie-no-subscription ceph-tentacle-trixie; do
        proxmox-offline-mirror mirror snapshot create "$m"
    done

    proxmox-offline-mirror config media add --id airgap \
      --mirrors debian-trixie --mirrors debian-trixie-updates --mirrors debian-trixie-security \
      --mirrors pve-trixie-no-subscription --mirrors pbs-trixie-no-subscription \
      --mirrors ceph-tentacle-trixie \
      --sync true --verify-mode size --mountpoint /mnt/medium
    proxmox-offline-mirror medium sync airgap
    proxmox-offline-mirror mirror gc        # Platz nicht mehr referenzierter Dateien freigeben
    ```
3. **Transfer** des Mediums nach eurem Schleusenprozess (Malware-Scan, Protokoll, Vier-Augen-Prinzip).
4. **Innen:** die Mirror-Verzeichnisse vom Medium auf den internen Mirror-Webserver unter `/srv/www/repo/` kopieren, datierte Snapshot-Verzeichnisse behalten und pro Mirror zwei Symlinks auf einen Snapshot zeigen lassen: `testing` und `production`. Das übernimmt [`update-proxmox/10-mirror-snapshot.sh`](../update-proxmox/10-mirror-snapshot.sh) in diesem Repo. Auslieferung nur lesend per nginx unter `http://repo.intern.example.de/`.
5. **APT-Quellen auf den Knoten** (deb822). Der Kanal steckt in einem Pfadelement; `apt` prüft die Signaturen erneut mit den Schlüsselbunden, die Proxmox schon mitbringt:

    `/etc/apt/sources.list.d/debian.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie
    Suites: trixie
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie-updates
    Suites: trixie-updates
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie-security
    Suites: trixie-security
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
    ```

    `/etc/apt/sources.list.d/proxmox.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/pve-trixie-no-subscription
    Suites: trixie
    Components: pve-no-subscription
    Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
    ```

    `/etc/apt/sources.list.d/ceph.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/ceph-tentacle-trixie
    Suites: trixie
    Components: no-subscription
    Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
    ```

    `pve-enterprise.sources` und `ceph.sources`-Einträge, die auf `enterprise.proxmox.com` zeigen, entfernen oder abschalten. Die genaue Verzeichnisstruktur unter jedem Mirror hängt davon ab, wie das Medium kopiert wird; prüfen, ob `http://repo.intern.example.de/production/pve-trixie-no-subscription/dists/trixie/Release` existiert.

## Schritt 3: Knoten installieren

Die Knoten werden unbeaufsichtigt von einem vorbereiteten ISO installiert. So sind alle drei gleich, und ein defekter Knoten ist in Minuten neu aufgebaut.

1. **ISO prüfen**, außen, bevor es durch die Schleuse geht: SHA256-Summe mit dem Wert auf der Proxmox-Downloadseite vergleichen.
2. **UEFI-Einstellungen** auf jedem Server: UEFI-Modus, Secure Boot an, Virtualisierung (VT-x/AMD-V) und IOMMU (VT-d/AMD-Vi) an, ungenutzte Onboard-Geräte aus, Bootreihenfolge Platte → USB nur zur Installation, Firmware-/BIOS-Passwort gesetzt und versiegelt, BMC-Passwort geändert.
3. **Antwortdatei** pro Knoten, z. B. `answer-pve1.toml`. Den Passwort-Hash mit `openssl passwd -6` erzeugen, das Klartext-Passwort versiegeln:

    ```
    [global]
    keyboard = "de"
    country = "de"
    fqdn = "pve1.intern.example.de"
    mailto = "pve-alerts@intern.example.de"
    timezone = "Europe/Berlin"
    root-password-hashed = "<Hash aus openssl passwd -6>"
    root-ssh-keys = ["sk-ssh-ed25519@openssh.com AAAA... admin1-yubikey"]

    [network]
    source = "from-answer"
    cidr = "10.10.0.11/24"
    dns = "10.20.0.11"
    gateway = "10.10.0.1"
    filter.ID_NET_NAME_MAC = "*<letzte 6 Hex-Ziffern der MAC der Management-NIC>"

    [disk-setup]
    filesystem = "zfs"
    zfs.raid = "raid1"
    disk-list = ["sda", "sdb"]
    ```

    `dns` zeigt auf einen IPA-Server; `/etc/hosts` (Schritt 4) hält den Cluster davon unabhängig.
4. **ISO vorbereiten und prüfen** (auf einer Admin-Workstation innen, mit `proxmox-auto-install-assistant` und `xorriso` aus dem internen Mirror):

    ```
    proxmox-auto-install-assistant validate-answer answer-pve1.toml
    proxmox-auto-install-assistant prepare-iso proxmox-ve_9.2-1.iso \
      --fetch-from iso --answer-file answer-pve1.toml
    ```

    Mit `--fetch-from partition` dient ein ISO für alle Knoten, und jeder USB-Stick trägt seine eigene `answer.toml` auf einer Partition mit dem Label `PROXMOX-AIS`.
5. **Starten und prüfen:** nach der Installation `pveversion -v`, `mokutil --sb-state` (zeigt SecureBoot enabled), `zpool status rpool` (beide Platten ONLINE), `ip -br a`.

## Schritt 4: Jeden Knoten härten

Jeder Knoten behält die Proxmox-Standards und bekommt gezielte Härtung an den Stellen, die Angreifer nutzen: Paketquellen, SSH, Dienste, Logging und Zeit.

1. **Interne Repositories und Update:** die Quellen durch die Dateien aus Schritt 2 ersetzen, dann:

    ```
    rm -f /etc/apt/sources.list.d/pve-enterprise.sources
    apt update && apt full-upgrade
    ```

    Den Hinweis „keine gültige Subscription“ nur entfernen, wenn eure Richtlinie das Patchen von UI-Dateien erlaubt; die Funktion beeinträchtigt er nicht.
2. **Hosts-Datei** auf jedem Knoten (identisch):

    ```
    10.10.0.11 pve1.intern.example.de pve1
    10.10.0.12 pve2.intern.example.de pve2
    10.10.0.13 pve3.intern.example.de pve3
    10.10.0.21 pbs1.intern.example.de pbs1
    ```
3. **SSH.** Proxmox braucht Root-SSH zwischen den Knoten (Migration, Cluster-Aufgaben; Schlüssel in `/etc/pve/priv/authorized_keys`). Root-Logins bleiben also, aber nur mit Schlüssel und nur aus bekannten Netzen. `/etc/ssh/sshd_config.d/10-hardening.conf`:

    ```
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    X11Forwarding no
    AllowTcpForwarding no
    MaxAuthTries 3
    LoginGraceTime 30

    Match Address 10.10.0.0/24,10.30.0.0/24,10.31.0.0/24,10.42.0.0/24
        PermitRootLogin prohibit-password
        AllowTcpForwarding yes
    ```

    Admins melden sich als root mit persönlichen FIDO2-SSH-Schlüsseln (`sk-ssh-ed25519`) an, deren Kommentar die Person nennt, aus dem Management-VLAN. Die Proxmox-Knoten werden nicht als FreeIPA-Clients eingebunden: Sonst hinge der Zugang zu den Knoten an VMs, die auf demselben Cluster laufen.
4. **Ungenutzte Dienste aus:** `systemctl disable --now rpcbind.socket rpcbind.service`, sofern kein NFS-Speicher genutzt wird; `postfix` bleibt, leitet aber nur an das interne SMTP-Relay weiter (`relayhost = [smtp.intern.example.de]`, `inet_interfaces = loopback-only`).
5. **Zeit:** `/etc/chrony/sources.d/internal.sources`:

    ```
    server ntp1.intern.example.de iburst
    server ntp2.intern.example.de iburst
    ```

    Die Debian-Pool-Zeile aus `/etc/chrony/chrony.conf` entfernen, dann `systemctl restart chrony && chronyc sources`.
6. **Logging:** `apt install auditd rsyslog`; Weiterleitung an den internen Log-Server (`/etc/rsyslog.d/90-remote.conf`: `*.* @@log.intern.example.de:514`). Audit-Regeln für Änderungen an `/etc/pve`, `/etc/ssh`, `/etc/passwd` sowie für `sudo`/`su`.
7. **Kernel und AppArmor:** AppArmor eingeschaltet lassen (Proxmox bringt Profile für LXC mit). IP-Forwarding nicht global abschalten: Bridges und SDN brauchen es; stattdessen filtert die PVE-Firewall (Schritt 6).
8. **Root-Passwort und BMC:** Root-Passwort aus der Antwortdatei versiegelt, nur an der Konsole oder per BMC genutzt; `root@pam` bekommt in Schritt 8 zusätzlich WebAuthn.
9. **Prüfen:** `ss -tulpn` zeigt nur erwartete Dienste (sshd, pveproxy 8006, spiceproxy 3128, corosync, chronyd, postfix auf Loopback, rpcbind weg). Optional: `apt install lynis && lynis audit system` und den Bericht als Ausgangsstand aufbewahren.

## Schritt 5: Cluster anlegen

Corosync läuft auf zwei eigenen Wegen, damit der Ausfall eines Switches oder einer NIC das Quorum nicht kostet.

1. Auf `pve1`:

    ```
    pvecm create pve-cluster --link0 10.30.0.11 --link1 10.31.0.11
    ```
2. Auf `pve2` und `pve3` (fragt einmal nach dem Root-Passwort von `pve1`, alternativ `--use_ssh`):

    ```
    pvecm add 10.10.0.11 --link0 10.30.0.12 --link1 10.31.0.12   # auf pve2
    pvecm add 10.10.0.11 --link0 10.30.0.13 --link1 10.31.0.13   # auf pve3
    ```
3. Prüfen:

    ```
    pvecm status            # Quorate: Yes, 3 Knoten
    corosync-cfgtool -s     # beide Links auf jedem Knoten verbunden
    ```
4. **Regeln:** einen Knoten nach dem Beitritt nie umbenennen und seine Corosync-IPs nie ändern; nie Migrations- oder Speicherverkehr auf die Corosync-Wege legen; ein Cluster aus drei Knoten braucht kein QDevice. Ein QDevice nur ergänzen, wenn die Knotenzahl gerade wird.
5. **Migrationsnetz** in `/etc/pve/datacenter.cfg`:

    ```
    migration: secure,network=10.42.0.0/24
    ```

## Schritt 6: Netz und Firewall

Jeder Knoten bekommt eine VLAN-fähige Bridge für Management-, Backup- und Gast-VLANs sowie eigene Schnittstellen für Corosync, Ceph, Migration und iSCSI; die PVE-Firewall verwirft alles, was nicht ausdrücklich erlaubt ist.

1. **`/etc/network/interfaces` auf `pve1`** (Namen und Hostteile anpassen):

    ```
    auto lo
    iface lo inet loopback

    auto eno1
    iface eno1 inet manual
    auto eno2
    iface eno2 inet manual

    auto bond0
    iface bond0 inet manual
        bond-slaves eno1 eno2
        bond-mode 802.3ad
        bond-miimon 100
        bond-xmit-hash-policy layer3+4

    auto vmbr0
    iface vmbr0 inet manual
        bridge-ports bond0
        bridge-stp off
        bridge-fd 0
        bridge-vlan-aware yes
        bridge-vids 10 50 100-199

    auto vmbr0.10
    iface vmbr0.10 inet static
        address 10.10.0.11/24
        gateway 10.10.0.1

    auto vmbr0.50
    iface vmbr0.50 inet static
        address 10.50.0.11/24

    auto eno3
    iface eno3 inet static
        address 10.30.0.11/24
    auto eno4
    iface eno4 inet static
        address 10.31.0.11/24

    auto bond1
    iface bond1 inet manual
        bond-slaves ens2f0 ens2f1
        bond-mode 802.3ad
        bond-miimon 100
        bond-xmit-hash-policy layer3+4
        mtu 9000

    auto bond1.40
    iface bond1.40 inet static
        address 10.40.0.11/24
        mtu 9000
    auto bond1.41
    iface bond1.41 inet static
        address 10.41.0.11/24
        mtu 9000
    auto bond1.42
    iface bond1.42 inet static
        address 10.42.0.11/24
        mtu 9000

    auto ens1f0
    iface ens1f0 inet static
        address 10.60.0.11/24
        mtu 9000
    auto ens1f1
    iface ens1f1 inet static
        address 10.61.0.11/24
        mtu 9000
    ```

    MTU 9000 nur, wenn jeder Switch-Port und das SAN Jumbo Frames durchgehend unterstützen; testen mit `ping -M do -s 8972 10.40.0.12`. Übernehmen mit `ifreload -a`.
2. **Firewall auf Rechenzentrumsebene.** Vor dem Einschalten eine BMC-Konsole offen halten: Eine falsche Regel sperrt dich aus. `/etc/pve/firewall/cluster.fw`:

    ```
    [OPTIONS]
    enable: 1
    policy_in: DROP
    policy_out: ACCEPT

    [IPSET management]
    10.10.0.0/24

    [IPSET ipa]
    10.20.0.11
    10.20.0.12
    10.20.0.13

    [IPSET checkmk]
    10.10.0.60

    [RULES]
    IN ACCEPT -source +management -p tcp -dport 8006
    IN ACCEPT -source +management -p tcp -dport 22
    IN ACCEPT -source +management -p icmp
    IN ACCEPT -source 10.42.0.0/24 -p tcp -dport 22
    IN ACCEPT -source 10.42.0.0/24 -p tcp -dport 60000:60050
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 3300
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 6789
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 6800:7568
    IN ACCEPT -source 10.41.0.0/24 -p tcp -dport 6800:7568
    IN ACCEPT -source +ipa -p tcp -dport 80
    IN ACCEPT -source +checkmk -p tcp -dport 6556
    ```

    Das IP-Set `management` ist besonders: Proxmox erlaubt von dort immer Weboberfläche und SSH. Corosync-Verkehr auf den Cluster-Wegen ist bei eingeschalteter Firewall automatisch erlaubt. Die iSCSI-Schnittstellen bekommen keine eingehenden Regeln: Die Knoten bauen die Verbindungen zum SAN nur selbst auf.
3. **Firewall auf VM-Ebene:** Firewall an jeder VM-NIC einschalten (`firewall=1`), Standard `policy_in: DROP` pro VM, Regeln pro VM oder über Sicherheitsgruppen (`[group web]` in `cluster.fw`).
4. **Prüfen von außerhalb des Management-VLANs:** `curl -k https://10.10.0.11:8006` muss in ein Timeout laufen; von innen muss es antworten.

## Schritt 7: Speicher

Ceph trägt die normalen VM-Platten, das SAN trägt große oder Massen-VMs als Shared LVM; beide sind von jedem Knoten erreichbar, damit HA und Live-Migration auf beiden Stufen funktionieren.

**Ceph**

1. Ceph-Pakete aus dem internen Mirror auf jedem Knoten installieren. `pveceph install` schreibt eine eigene `ceph.sources`; falls sie geändert wurde, danach wieder auf den internen Mirror zeigen lassen und `apt update` ausführen:

    ```
    pveceph install --repository no-subscription --version tentacle
    cat /etc/apt/sources.list.d/ceph.sources     # muss auf repo.intern.example.de zeigen
    ```
2. Initialisieren, Monitore, Manager und OSDs anlegen:

    ```
    pveceph init --network 10.40.0.0/24 --cluster-network 10.41.0.0/24   # einmal, auf pve1
    pveceph mon create                                                   # auf jedem Knoten
    pveceph mgr create                                                   # auf jedem Knoten
    pveceph osd create /dev/nvme1n1                                      # pro Datenplatte, pro Knoten
    ```
3. Pool und Speicher (size 3, min_size 2 sind Standard):

    ```
    pveceph pool create vm-ceph --add_storages
    ceph -s          # HEALTH_OK, 3 Mons, 3 Mgrs, alle OSDs up/in
    ```
4. Regeln: nie `min_size 1` setzen; mindestens 20 % Rohkapazität frei halten, damit nach einem Knotenausfall neu verteilt werden kann; vor geplanten Neustarts `noout` setzen (Schritt 13).

**iSCSI-SAN mit Multipath (zweite VM-Stufe)**

1. Pakete und Initiator-Name auf jedem Knoten:

    ```
    apt install open-iscsi multipath-tools
    cat /etc/iscsi/initiatorname.iscsi      # IQN jedes Knotens an den SAN-Admin geben
    ```

    Der SAN-Admin legt eine Host-Gruppe mit den drei IQNs an und weist ihr die LUN `san-vm01` zu.
2. Auf beiden Pfaden suchen und anmelden, automatisch beim Start:

    ```
    iscsiadm -m discovery -t sendtargets -p 10.60.0.250
    iscsiadm -m discovery -t sendtargets -p 10.61.0.250
    iscsiadm -m node --op update -n node.startup -v automatic
    iscsiadm -m node --login
    ```
3. `/etc/multipath.conf` (herstellerspezifische `devices`-Einstellungen aus dem Linux-Host-Handbuch des SAN-Herstellers übernehmen):

    ```
    defaults {
        user_friendly_names yes
        find_multipaths     yes
        polling_interval    5
    }
    blacklist {
        devnode "^(rbd|nbd|zd)[0-9]*"
    }
    multipaths {
        multipath {
            wwid  <WWID von san-vm01 aus /lib/udev/scsi_id -g -u -d /dev/sdX>
            alias san-vm01
        }
    }
    ```

    ```
    multipath -a <WWID>
    systemctl enable --now multipathd && multipath -r
    multipath -ll          # san-vm01 mit 2 aktiven Pfaden
    ```
4. LVM auf dem Multipath-Gerät (einmal, auf einem Knoten) und gemeinsamer Speicher für den Cluster:

    ```
    pvcreate /dev/mapper/san-vm01
    vgcreate vg_san_vm /dev/mapper/san-vm01
    pvesm add lvm san-vm --vgname vg_san_vm --shared 1 --content images
    ```

    `multipath -ll` und `vgs` auf `pve2` und `pve3` ausführen: Beide müssen das Gerät und die Volume Group zeigen.
5. **Grenzen dieser Stufe:** Shared LVM ist thick provisioniert. Proxmox VE 9 kann auf Shared LVM Snapshots als Volume-Kette anlegen, aber diese Snapshot-Option ist noch experimentell; nicht produktiv einschalten. Backups über PBS funktionieren ohne Storage-Snapshots.

**ISOs und Vorlagen:** Ein CephFS-Speicher (`pveceph fs create --name cephfs --add-storage`) hält ISO-Images und Container-Vorlagen für alle Knoten. Cloud-init-VM-Vorlagen nur aus internen Images bauen; nie Images aus dem Cluster heraus herunterladen.

## Schritt 8: Anmeldung und Zugriff

Personen melden sich über FreeIPA mit WebAuthn an, Automatisierung nutzt API-Tokens, und `root@pam` ist der versiegelte Notzugang für den Fall, dass FreeIPA ausfällt.

1. **IPA-CA auf den Knoten:** `/etc/ipa/ca.crt` von einem IPA-Server nach `/etc/pve/priv/ipa-ca.crt` (clusterweit) und nach `/usr/local/share/ca-certificates/ipa-ca.crt` auf jedem Knoten kopieren, dann `update-ca-certificates`.
2. **FreeIPA-Seite:** Gruppen `proxmox-admins`, `proxmox-operators`, `proxmox-auditors` und ein Bind-Konto `uid=proxmox,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de` (siehe FreeIPA-Anleitung, Schritt 12). Admin-Konten, die nur per Passkey arbeiten, haben kein Passwort und können sich nicht per LDAP anmelden; jeder Admin bekommt ein separates Passwortkonto wie `mmuster-pve`, in Proxmox mit WebAuthn geschützt.
3. **LDAP-Realm** (einmal, auf einem beliebigen Knoten):

    ```
    BASE=dc=ipa,dc=intern,dc=example,dc=de
    pveum realm add ipa --type ldap \
      --server1 ipa1.ipa.intern.example.de --server2 ipa2.ipa.intern.example.de \
      --port 636 --mode ldaps --verify 1 --capath /etc/pve/priv/ipa-ca.crt \
      --base_dn cn=users,cn=accounts,$BASE --user_attr uid \
      --bind_dn uid=proxmox,cn=sysaccounts,cn=etc,$BASE --password '<Bind-Passwort>' \
      --filter "(|(memberOf=cn=proxmox-admins,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-operators,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-auditors,cn=groups,cn=accounts,$BASE))" \
      --group_dn cn=groups,cn=accounts,$BASE --group_name_attr cn \
      --group_filter '(|(cn=proxmox-admins)(cn=proxmox-operators)(cn=proxmox-auditors))' \
      --sync_attributes email=mail,firstname=givenName,lastname=sn \
      --sync-defaults-options 'scope=both,enable-new=1,remove-vanished=acl;entry;properties'
    ```

    Das Bind-Passwort möglichst interaktiv eingeben (`pveum realm modify ipa --password` fragt nach), sonst die Zeile aus der Shell-History löschen.
4. **Sync und Rechte.** Synchronisierte Gruppen bekommen den Realm als Endung:

    ```
    pveum realm sync ipa --dry-run 1
    pveum realm sync ipa
    pveum acl modify / --groups proxmox-admins-ipa --roles Administrator
    pveum acl modify /vms --groups proxmox-operators-ipa --roles PVEVMUser
    pveum acl modify / --groups proxmox-auditors-ipa --roles PVEAuditor
    ```

    Einen Realm-Sync-Job anlegen (Rechenzentrum → Realms → Sync Jobs, stündlich), damit gesperrte FreeIPA-Konten den Zugriff innerhalb einer Stunde verlieren.
5. **WebAuthn:** Rechenzentrum → Optionen → WebAuthn-Einstellungen: als ID die gemeinsame Domain `intern.example.de` setzen, damit die Keys unter jedem Knotennamen funktionieren. Jedes Personenkonto registriert einen FIDO2-Key unter Rechenzentrum → Berechtigungen → Zwei-Faktor, dazu einen Ersatz-Key. Die Oberfläche immer per Name öffnen (`https://pve1.intern.example.de:8006`), nie per IP: WebAuthn funktioniert nicht mit IP-Adressen.
6. **API-Tokens für Automatisierung** mit Rechtetrennung, z. B. für Checkmk:

    ```
    pveum user add monitoring@pve --comment "Checkmk special agent"
    pveum user token add monitoring@pve checkmk --privsep 1
    pveum acl modify / --tokens 'monitoring@pve!checkmk' --roles PVEAuditor
    ```
7. **Notzugang `root@pam`:** langes Passwort plus WebAuthn, versiegelt mit den BMC-Passwörtern. Eine Anmeldung testen, während alle IPA-VMs heruntergefahren sind.
8. **pveproxy-Zertifikat von der FreeIPA-CA per ACME.** ACME einmal auf FreeIPA einschalten (`ipa-acme-manage enable`), dann auf jedem Knoten:

    ```
    pvenode acme account register default pve-admin@intern.example.de
    #   Directory endpoints: "Custom" wählen, URL: https://ipa-ca.ipa.intern.example.de/acme/directory
    pvenode config set --acme domains=pve1.intern.example.de
    pvenode acme cert order
    ```

    Für die http-01-Prüfung müssen die IPA-Server Port 80 auf dem Knoten erreichen (Firewall-Regel aus Schritt 6). Proxmox erneuert automatisch. Ausweg ohne ACME: mit `ipa cert-request` ein Zertifikat für einen Host-Eintrag anfordern und unter Knoten → System → Zertifikate hochladen; vor Ablauf erneuern.
9. **Oberfläche nur aus dem Management-VLAN:** setzt die Firewall aus Schritt 6 durch.

## Schritt 9: Hochverfügbarkeit

HA startet Gäste innerhalb weniger Minuten auf den verbleibenden Knoten neu; Affinitätsregeln halten kritische VMs, vor allem die drei FreeIPA-Server, auf verschiedenen Knoten.

1. **Ressourcen hinzufügen** (nur VMs auf Ceph oder der SAN-Stufe):

    ```
    ha-manager add vm:201 --state started     # ipa1
    ha-manager add vm:202 --state started     # ipa2
    ha-manager add vm:203 --state started     # ipa3
    ```
2. **Regeln.** In Proxmox VE 9 ersetzen HA-Regeln die bisherigen HA-Gruppen und bieten Knoten- und Ressourcen-Affinität:

    ```
    ha-manager rules add resource-affinity ipa-apart --resources vm:201,vm:202,vm:203 --affinity negative
    ha-manager rules config
    ```

    Knoten-Affinitätsregeln (`ha-manager rules add node-affinity …`) binden VMs an bevorzugte Knoten, wo Lizenzen oder Hardware das verlangen.
3. **Fencing:** HA nutzt einen Watchdog (standardmäßig softdog oder den BMC-Watchdog). Ein Knoten, der das Quorum verliert, setzt sich selbst zurück, bevor seine Gäste anderswo starten. Den Watchdog auf HA-Knoten nie abschalten.
4. **Wartungsmodus** für geplante Arbeiten:

    ```
    ha-manager crm-command node-maintenance enable pve1
    ha-manager status          # warten, bis keine HA-Ressource mehr auf pve1 läuft
    ha-manager crm-command node-maintenance disable pve1
    ```

    Für clusterweite Arbeiten (z. B. Switch-Wartung) kann man den HA-Manager seit Proxmox VE 9.2 clusterweit „disarmen“ und wieder „armen“.
5. **Testen:** einen Knotenausfall in der Abnahme (Schritt 12) prüfen, nicht im Produktivbetrieb.

## Schritt 10: Backups mit Proxmox Backup Server

Der PBS speichert verschlüsselte, deduplizierte Backups auf einer SAN-LUN und kopiert sie auf ein Offline-Medium, weil der Haupt-Datastore das SAN mit der zweiten VM-Stufe teilt.

1. **PBS installieren** auf eigener Hardware, mit derselben Methode wie Schritt 3 (Antwortdatei, Secure Boot, ZFS-RAID1-Boot), und härten wie Schritt 4 (internes Repo `pbs-trixie-no-subscription`, SSH, chrony, Logging, Firewall: 8007 nur aus Backup- und Management-Netz).
2. **Datastore im SAN.** `pbs1` per iSCSI-Multipath wie in Schritt 7 an seine eigene LUN `san-pbs01` anbinden, dann:

    ```
    mkfs.xfs -L pbs-store1 /dev/mapper/san-pbs01
    mkdir -p /mnt/datastore/store1
    echo 'LABEL=pbs-store1 /mnt/datastore/store1 xfs defaults,_netdev,x-systemd.requires=multipathd.service 0 0' >> /etc/fstab
    mount /mnt/datastore/store1
    proxmox-backup-manager datastore create store1 /mnt/datastore/store1
    ```

    Eine eigene LUN verwenden, möglichst auf anderen SAN-Platten oder einem anderen Array als `san-vm01`.
3. **PBS-Benutzer und Token für PVE:**

    ```
    proxmox-backup-manager user create pve@pbs
    proxmox-backup-manager user generate-token pve@pbs cluster
    proxmox-backup-manager acl update /datastore/store1 DatastoreBackup --auth-id 'pve@pbs!cluster'
    proxmox-backup-manager cert info | grep Fingerprint
    ```
4. **PBS in PVE einbinden, mit clientseitiger Verschlüsselung:**

    ```
    pvesm add pbs pbs1 --server 10.50.0.21 --datastore store1 \
      --username 'pve@pbs!cluster' --password '<Token-Secret>' \
      --fingerprint '<Fingerprint>' --encryption-key autogen
    proxmox-backup-client key paperkey /etc/pve/priv/storage/pbs1.enc --output-format text
    ```

    Den Papierschlüssel zweimal drucken, beide Exemplare versiegeln, in zwei getrennten Tresoren aufbewahren. Ohne diesen Schlüssel lässt sich kein Backup wiederherstellen.
5. **Zeitpläne:** tägliches Backup aller VMs (Rechenzentrum → Backup, Modus Snapshot, Speicher `pbs1`), Prune auf dem PBS (z. B. keep-daily 14, keep-weekly 8, keep-monthly 12), Garbage Collection täglich nach dem Prune, Verify-Job wöchentlich (erneute Prüfung nach 30 Tagen).
6. **Offline-Kopie:** ein Wechsel-Datastore (USB-/RDX-Platte) auf `pbs1`, einmal pro Woche per Sync-Job aus `store1` befüllt, dann entnommen und offline gelagert; mindestens zwei Medien im Wechsel. Der PBS kann einen Wechsel-Datastore nach Abschluss eines Sync-Jobs automatisch aushängen. Alternativ ein zweiter PBS in einem anderen Brandabschnitt oder Band.
7. **Zugriff:** LDAP-Realm an FreeIPA und WebAuthn auf dem PBS wie auf PVE; `root@pam` versiegelt.
8. **Wiederherstellungstests:** monatlich eine vollständige VM-Wiederherstellung in ein isoliertes Netz und eine Einzeldatei-Wiederherstellung (File-Restore in der Oberfläche).

## Schritt 11: Monitoring und Logging

Jeder Fehler, der Verfügbarkeit oder Backups gefährdet, löst einen Alarm in Checkmk oder über das PVE-Benachrichtigungssystem aus, bevor Nutzer ihn bemerken.

1. **Checkmk-Agent** auf allen Knoten und `pbs1` (Paket von eurem Checkmk-Server, Port 6556 nur vom Checkmk-Server), dazu der Proxmox-VE-Spezialagent mit dem Token `monitoring@pve!checkmk` aus Schritt 8.
2. **PVE-Benachrichtigungen:** Rechenzentrum → Benachrichtigungen → SMTP-Ziel auf `smtp.intern.example.de` anlegen, dazu Matcher für die Schweregrade `error` und `warning` (fehlgeschlagene Backups, Fencing, Replikation, verfügbare Paket-Updates).
3. **Worauf alarmieren:**

    | Zustand | Quelle |
    | --- | --- |
    | Cluster ohne Quorum, Corosync-Link down | Checkmk-Spezialagent, `corosync-cfgtool -s` |
    | Ceph nicht `HEALTH_OK`, OSD down, > 75 % belegt | Checkmk-Ceph-Checks |
    | Multipath mit weniger als 2 aktiven Pfaden | Checkmk-Agent (`multipath -ll`) |
    | HA-Ressource im Fehlerzustand oder Fencing-Ereignis | PVE-Benachrichtigungen |
    | Backup-Job fehlgeschlagen, Verify fehlgeschlagen, Datastore > 80 % | PVE-/PBS-Benachrichtigungen |
    | SMART-Fehler, ZFS-Pool degradiert | Checkmk-Agent, ZED-Mails |
    | pveproxy-Zertifikat läuft in < 14 Tagen ab | Checkmk-Zertifikats-Check |
    | Zeitabweichung > 50 ms | Checkmk-NTP-Check |
4. **Logs** zentral per rsyslog (Schritt 4); mindestens 90 Tage aufbewahren.

## Schritt 12: Abnahme

Der Cluster geht in Betrieb, wenn jede Zeile unten ihr erwartetes Ergebnis liefert.

| Test | Erwartung |
| --- | --- |
| Eine VM auf Ceph und eine auf `san-vm` zwischen allen Knoten live migrieren | keine Unterbrechung außer einer kurzen Pause |
| `pve2` per BMC ausschalten | Quorum bleibt, HA-VMs starten in ca. 2–3 min auf `pve1`/`pve3`, `ipa1–3` bleiben auf verschiedenen Knoten |
| Corosync link0 an einem Knoten ziehen | `corosync-cfgtool -s` zeigt Verkehr über link1, kein Fencing |
| Einen iSCSI-Pfad ziehen | `multipath -ll` zeigt 1 aktiven Pfad, VMs auf `san-vm` laufen weiter |
| Ceph-Netz an einem Knoten trennen | OSDs dieses Knotens werden down markiert, VMs laufen von den Replikaten weiter, HEALTH_WARN, dann Recovery |
| Eine VM sichern und unter neuer VM-ID wiederherstellen | VM startet, Daten identisch |
| Einzeldatei aus einem Backup wiederherstellen | Datei zurückgeholt |
| Wiederherstellung mit dem Papierschlüssel auf einem frischen PBS-Client | Entschlüsselung funktioniert |
| Anmeldung `mmuster-pve@ipa` mit Passwort und FIDO2-Key | Zugriff mit Rolle Administrator |
| Anmeldung eines FreeIPA-Benutzers außerhalb der Proxmox-Gruppen | abgelehnt |
| Alle IPA-VMs herunterfahren, Anmeldung als `root@pam` mit Key | funktioniert; Cluster und Gäste unbeeinträchtigt |
| `https://pve1:8006` von außerhalb des Management-VLANs öffnen | Verbindung läuft ins Timeout |
| `pve1` aus dem Kanal `testing` aktualisieren (Schritt 13) | Knoten kommt zurück, Ceph HEALTH_OK, keine Regressionen |
| `ss -tulpn` auf jedem Knoten | nur die Dienste aus Schritt 4 |

## Schritt 13: Betrieb

| Aufgabe | Rhythmus | Wie |
| --- | --- | --- |
| Paket-Updates | monatlich; Sicherheitskorrekturen zeitnah | Neuer Snapshot → `testing` auf `pve1` für einige Tage → `production` → `pve2`, `pve3`, `pbs1` nacheinander, mit [`update-proxmox/20-pve-node-update.sh`](../update-proxmox/20-pve-node-update.sh) |
| Kernel-Updates | mit den Paket-Updates | Knoten für Knoten neu starten; vorherigen Kernel behalten (`proxmox-boot-tool kernel list`) |
| Hauptversion (z. B. 9 → 10) | nach Erscheinen und Test | Offizielle Upgrade-Anleitung und Prüfskript (Art `pve9to10`), ggf. Ceph zuerst, ein Knoten nach dem anderen |
| Backups: Prune, GC, Verify | automatisch | Jobergebnisse wöchentlich prüfen |
| Offline-Backup-Kopie | wöchentlich | Wechsel-Datastore einhängen, synchronisieren, aushängen, offline lagern |
| Wiederherstellungstest | monatlich | Vollständige VM und Einzeldatei, dokumentiert |
| Zertifikate | automatisch (ACME) | Ablaufalarme prüfen |
| Rechteprüfung | vierteljährlich | Mitglieder der `proxmox-*`-Gruppen, API-Tokens, registrierte FIDO2-Keys, SSH-Schlüssel in `/etc/pve/priv/authorized_keys` |
| Kapazitätsprüfung | vierteljährlich | Ceph-Belegung < 70 %, SAN-LUNs, PBS-Datastore, RAM-Reserve für einen Knotenausfall |
| Notzugangstest | jährlich | `root@pam`- und BMC-Anmeldungen, neu versiegeln |

**Rollendes Update eines Knotens** (von Hand; automatisiert in `update-proxmox/20-pve-node-update.sh`)

```
ha-manager crm-command node-maintenance enable pve1
# warten, bis ha-manager status keine HA-Ressourcen mehr auf pve1 zeigt; Nicht-HA-VMs von Hand migrieren
ceph osd set noout
apt update && apt full-upgrade
reboot
# nachdem der Knoten zurück ist:
pvecm status && ceph -s
ceph osd unset noout
ha-manager crm-command node-maintenance disable pve1
```

Nie mehr als einen Knoten gleichzeitig aktualisieren und vor dem nächsten Knoten auf `HEALTH_OK` warten.

**Notfälle**

- *Ein Knoten verloren:* mit `pvecm delnode pveN` und `pveceph`-Aufräumen von OSDs/Mon entfernen, aus der Antwortdatei mit gleichem Namen und gleichen IPs neu installieren, wieder beitreten (Schritt 5), Mon/Mgr/OSDs neu anlegen.
- *Quorum verloren (zwei Knoten weg):* `pvecm expected 1` nie auf mehr als einem Knoten verwenden; zuerst Knoten zurückholen. Nur in einem dokumentierten Notfall die erwarteten Stimmen auf dem verbleibenden Knoten setzen.
- *Ceph degradiert:* nicht mehrere Knoten neu starten; Recovery abschließen lassen; `ceph health detail` prüfen.
- *Ganzer Cluster verloren:* drei Knoten neu installieren, Ceph neu aufbauen, zuerst die FreeIPA-VMs aus dem PBS wiederherstellen (Papierschlüssel), danach den Rest nach Priorität.
- *FreeIPA ausgefallen:* als `root@pam` anmelden, IPA-VMs neu starten oder wiederherstellen; Proxmox selbst läuft weiter.

## Akzeptierte Risiken und offene Punkte

Die Härtungsstufe ist „Proxmox-Standard plus gezielte Härtung“. Statt einer CIS-Abweichungsliste hält diese Tabelle die bewusst akzeptierten Risiken fest.

| Punkt | Grund | Ausgleich |
| --- | --- | --- |
| Root-SSH zwischen den Knoten | Von Proxmox für Migration und Cluster-Aufgaben verlangt | Nur Schlüssel, nur aus Management-, Corosync- und Migrationsnetz |
| Keine Verschlüsselung der Host-Platten | Neustarts ohne Eingriff | Zutrittskontrolle, verschlüsselte Backups, Platten bei Außerbetriebnahme gelöscht oder vernichtet |
| No-Subscription-Repository | Entscheidung aus Kostengründen | Kanal `testing` zuerst auf einem Knoten, PBS-Backups vor Updates, Rückfall auf den vorherigen Snapshot-Kanal |
| PBS-Datastore im selben SAN wie die zweite VM-Stufe | Entscheidung wegen vorhandener Hardware | Eigene LUN, wöchentliche Offline-Kopie auf Wechselmedien, Wiederherstellungstests |
| IP-Forwarding auf den Knoten aktiv | Nötig für Bridges und SDN | PVE-Firewall mit Default-Drop auf Host und VMs |
| Shared-LVM-Stufe ohne Snapshots | Snapshots als Volume-Kette sind experimentell | Backups über PBS; VMs mit vielen Snapshots bleiben auf Ceph |
| FreeIPA läuft auf dem Cluster, den es authentifiziert | Eine einzige Virtualisierungsplattform | `/etc/hosts`, `root@pam` und BMC-Zugang unabhängig von FreeIPA; negative Affinität für `ipa1–3` |

**Beim ersten Aufbau zu prüfen**

- [ ] Genauer Repository-Pfad und Komponente für Ceph Tentacle auf Trixie, und ob `pveceph install` die `ceph.sources` überschreibt (Schritt 7).
- [ ] Schlüssel `root-password-hashed` in der Antwortdatei und Plattenauswahl für die eingesetzte ISO-Version (`proxmox-auto-install-assistant validate-answer`).
- [ ] ACME-Verzeichnis-URL von FreeIPA und http-01-Prüfung von den IPA-Servern auf Port 80 der Knoten (Schritt 8).
- [ ] Herstellerspezifische Multipath-Einstellungen für das SAN und Startreihenfolge von iSCSI, Multipath und dem Mount des PBS-Datastores.
- [ ] Verzeichnisstruktur des kopierten POM-Mediums auf dem internen Mirror (Schritt 2) und ob `proxmox-offline-mirror medium diff` die Transfermenge verringert.
- [ ] Ob die PVE-Firewall auf das nftables-Backend umgestellt werden soll.
- [ ] Kompatibilität des Checkmk-Spezialagenten mit Proxmox VE 9.2.
- [ ] WebAuthn-ID und Origin-Einstellungen für den Zugriff über mehrere Knotennamen (Schritt 8).

## Quellen

- [Proxmox Offline Mirror: Offline-Medien](https://pom.proxmox.com/offline-media.html)
- [Proxmox Offline Mirror: Repository-Mirrors](https://pom.proxmox.com/offline-mirror.html)
- [Proxmox-Forum: FAQ zu Proxmox Offline Mirror](https://forum.proxmox.com/goto/post?id=500507)
- [Ankündigung Proxmox VE 9.2](https://forum.proxmox.com/threads/proxmox-virtual-environment-9-2-available.183741/)
- [Pressemitteilung Proxmox VE 9.2](https://www.proxmox.com/en/about/press-releases/proxmox-virtual-environment-9-2)
- [Proxmox-Wiki: Automatisierte Installation](https://pve.proxmox.com/wiki/Automated_Installation)
- [Proxmox-Wiki: Upgrade von 8 auf 9](https://pve.proxmox.com/wiki/Upgrade_from_8_to_9)
- [Proxmox-Wiki: Zertifikatsverwaltung](https://pve.proxmox.com/wiki/Certificate_Management)
- [ha-manager-Manpage (HA-Regeln)](https://pve.proxmox.com/pve-docs/ha-manager.1.html)
- [Pulumi-Proxmox-Provider: HA-Regeln](https://www.pulumi.com/registry/packages/proxmoxve/api-docs/harule/)
- [Proxmox-Forum: Shared LVM + iSCSI-Multipath und Volume-Chain-Snapshots](https://forum.proxmox.com/goto/post?id=816140)
- [NetApp: LVM mit iSCSI für Proxmox VE](https://docs.netapp.com/us-en/netapp-solutions-virtualization/proxmox/proxmox-ontap-iscsi.html)
- [Proxmox-Backup-Server-Roadmap](https://pbs.proxmox.com/wiki/Roadmap)
- [Proxmox Backup Server 4.2](https://forum.proxmox.com/threads/proxmox-backup-server-4-2-released.183130/)
- [Proxmox-Forum: interner ACME-Anbieter](https://forum.proxmox.com/goto/post?id=731803)
