# FreeIPA im Air-gapped-Netz einführen

Stand: 28.11.2026 · Original: [Claude-Dokument](https://claude.ai/artifact/FjKhU7hWHRRB6goqidkuPK)

Diese Anleitung führt FreeIPA in dreizehn Schritten ein: zwei bis drei gehärtete Rocky-Linux-9-VMs auf Proxmox, Admin-Anmeldung per FIDO2-Passkey mit Kerberos-Single-Sign-on, Ubuntu-Server als Clients. Alle Pakete kommen von der Rocky-DVD und danach aus dem internen Repository.

## Getroffene Entscheidungen

| Thema | Entscheidung | Folge im Alltag |
| --- | --- | --- |
| Härtung | CIS Level 2 Server (OpenSCAP-Profil `cis`) | Eigene Partitionen, unveränderliche Audit-Regeln (Änderung nur mit Neustart), Sitzungs-Timeout 15 min |
| FIPS-Modus | Nein | Moderne Krypto über die Systemrichtlinie `DEFAULT`, keine FIPS-Kompatibilitätsprobleme |
| Admin-Login | Passkey (FIDO2-Key mit PIN) | Funktioniert nur an eingebundenen Linux-Workstations mit gestecktem Key |
| Admin-Rechner | Linux-Workstations, in FreeIPA eingebunden | Anmeldung mit Passkey liefert ein Kerberos-Ticket für Web-UI, SSH und sudo |
| Web-UI | Erreichbar aus dem Admin-VLAN | Port 443 muss trotzdem für Clients offen sein (siehe Schritt 1) |
| Festplatten | LUKS, automatisch entsperrt über das vTPM der VM | Schützt kopierte Disk-Images, nicht vor Proxmox-Admins |

Beispielwerte in dieser Anleitung: Domain `ipa.intern.example.de`, Realm `IPA.INTERN.EXAMPLE.DE`, Server `ipa1`, `ipa2`, `ipa3`, Admin-VLAN `10.10.0.0/24`, Server-Netz `10.20.0.0/16`. Ersetze sie durch eure.

## Schritt 1: Planung

Domain und Realm lassen sich nach der Installation nicht mehr ändern. Deshalb werden sie zuerst festgelegt und dokumentiert.

1. **Domain und Realm:** eine Subdomain einer Domain, die euch gehört (z. B. `ipa.intern.example.de`). Kein `.local`, keine erfundene Top-Level-Domain. Der Realm ist dieselbe Domain in Großbuchstaben.
2. **Topologie:** drei Server, mindestens zwei. Jeder bekommt die Rollen CA und DNS, damit beim Ausfall eines Servers nichts fehlt. Die VMs laufen auf verschiedenen Proxmox-Knoten.
3. **DNS:** integriertes DNS von FreeIPA ohne Weiterleitung ins Internet (`--no-forwarders`). Gibt es schon einen internen DNS-Server, delegiert dieser die Zone `ipa.intern.example.de` an die IPA-Server.
4. **CA:** integrierte CA mit eigener Root (Standard). Das Root-Zertifikat kommt auf alle Clients und Workstations; `ipa-client-install` erledigt das für eingebundene Rechner.
5. **Zeit:** zwei interne NTP-Quellen (GPS oder DCF77). Kerberos scheitert ab etwa 5 Minuten Abweichung.
6. **Feste IPs** und Reverse-DNS für jeden IPA-Server.

## Netze und Ports

| Port | Protokoll | Von | Zweck |
| --- | --- | --- | --- |
| 22 | TCP | nur Admin-VLAN | SSH auf die IPA-Server |
| 53 | TCP/UDP | Clients, Admin-VLAN | DNS |
| 80, 443 | TCP | Clients, Admin-VLAN, Replikate | API, Einbindung, Zertifikatsstatus (OCSP/CRL), Web-UI |
| 88, 464 | TCP/UDP | Clients, Admin-VLAN, Replikate | Kerberos, Passwortänderung |
| 389, 636 | TCP | Clients, Admin-VLAN, Replikate | LDAP/LDAPS, Replikation |

Port 443 trägt Web-UI und API zugleich. Clients brauchen die API für Einbindung und Zertifikate, deshalb lässt sich die Web-UI nicht per Firewall nur aufs Admin-VLAN begrenzen. Der wirksame Schutz ist: Admin-Konten melden sich nur per Passkey an (Schritt 8), Clients bekommen keine Admin-Rechte. Alle anderen Netze erreichen die IPA-Server gar nicht.

## Schritt 2: Proxmox-VM anlegen

Jede IPA-VM bekommt UEFI mit Secure Boot, ein virtuelles TPM 2.0 und nur die nötigen Geräte. Beispiel für `ipa1` (IDs, Storage und VLAN anpassen):

```
qm create 201 --name ipa1 --ostype l26 --machine q35 \
  --bios ovmf --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=1 \
  --tpmstate0 local-lvm:1,version=v2.0 \
  --cpu x86-64-v3 --cores 2 --memory 8192 \
  --scsihw virtio-scsi-single --scsi0 local-lvm:80,iothread=1 \
  --net0 virtio,bridge=vmbr0,tag=20,firewall=1 \
  --rng0 source=/dev/urandom --agent enabled=1 \
  --ide2 local:iso/Rocky-9-x86_64-dvd.iso,media=cdrom --boot 'order=scsi0;ide2'
```

- **Ressourcen:** 2 vCPU, 8 GB RAM (4 GB Minimum), 80 GB Disk. Die DVD-ISO enthält BaseOS und AppStream mit allen FreeIPA-Paketen.
- **Keine überflüssigen Geräte:** kein USB-Passthrough, kein Audio, keine SPICE-Zwischenablage. Konsole nur über noVNC.
- **Proxmox-Firewall** für die VM einschalten, mit denselben Regeln wie in Schritt 1, dazu MAC- und IP-Filter gegen Spoofing.
- **Verteilung:** `ipa1` bis `ipa3` auf verschiedenen Knoten, abgesichert per HA-Regel (Anti-Affinität) oder fester Knotenzuordnung.
- **Backups:** Proxmox-Backups enthalten Disk und vTPM-Zustand. LUKS schützt sie deshalb nicht. Backups mit clientseitiger Verschlüsselung des Proxmox Backup Servers sichern, den Schlüssel offline verwahren.
- **Snapshots:** Ein einzelnes Replikat nie auf einen alten Snapshot zurücksetzen. Die Replikation gerät dadurch durcheinander. Ein defektes Replikat wird neu aufgesetzt (Schritt 6).
- **Proxmox-Zugang:** Wer Proxmox administriert, kontrolliert faktisch FreeIPA. Proxmox-Rollen knapp halten, 2FA für die Proxmox-Anmeldung.

## Schritt 3: Rocky Linux per Kickstart installieren

Die Installation per Kickstart legt die CIS-Partitionen und LUKS an und wendet das CIS-Level-2-Profil schon während der Installation an. So ist jede IPA-VM gleich aufgebaut und lässt sich jederzeit neu erzeugen. Die Datei liegt auf dem internen Repo-Server; Start mit dem Boot-Parameter `inst.ks=http://repo.intern.example.de/ks/ipa1.ks`.

```
text
lang de_DE.UTF-8
keyboard de
timezone Europe/Berlin --utc
timesource --ntp-server=ntp1.intern.example.de
timesource --ntp-server=ntp2.intern.example.de
network --bootproto=static --ip=10.20.0.11 --netmask=255.255.0.0 --gateway=10.20.0.1 --nameserver=10.20.0.53 --hostname=ipa1.ipa.intern.example.de --activate

rootpw --lock
user --name=notfall --groups=wheel --iscrypted --password=<Hash aus: openssl passwd -6>
bootloader --iscrypted --password=<Hash aus: grub2-mkpasswd-pbkdf2>

zerombr
clearpart --all --initlabel
part /boot/efi --fstype=efi --size=600
part /boot --fstype=xfs --size=1024
part pv.01 --size=1 --grow --encrypted --luks-version=luks2 --passphrase=<Wiederherstellungs-Passphrase>
volgroup vg_sys pv.01
logvol /              --vgname=vg_sys --name=root   --fstype=xfs --size=16384
logvol /home          --vgname=vg_sys --name=home   --fstype=xfs --size=2048
logvol /tmp           --vgname=vg_sys --name=tmp    --fstype=xfs --size=4096
logvol /var           --vgname=vg_sys --name=var    --fstype=xfs --size=20480
logvol /var/tmp       --vgname=vg_sys --name=vartmp --fstype=xfs --size=4096
logvol /var/log       --vgname=vg_sys --name=log    --fstype=xfs --size=8192
logvol /var/log/audit --vgname=vg_sys --name=audit  --fstype=xfs --size=4096
logvol swap           --vgname=vg_sys --name=swap   --size=4096

%packages
@^minimal-environment
openscap-scanner
scap-security-guide
clevis-dracut
clevis-luks
tpm2-tools
qemu-guest-agent
aide
%end

%addon com_redhat_oscap
  content-type = scap-security-guide
  profile = xccdf_org.ssgproject.content_profile_cis
%end
```

- **Profil:** `xccdf_org.ssgproject.content_profile_cis` ist im Paket `scap-security-guide` das Profil „CIS Level 2 – Server“. Es setzt u. a. Mount-Optionen (`nodev`, `nosuid`, `noexec` für `/tmp`, `/var/tmp`, `/dev/shm`), auditd, AIDE, SSH- und Passwortregeln.
- **Reihenfolge ist wichtig:** Das Profil wird jetzt angewendet, solange FreeIPA noch nicht installiert ist. Später nie wieder pauschal `oscap … --remediate` laufen lassen: Regeln wie „DNS-Server entfernen“ oder „Webserver entfernen“ würden FreeIPA zerstören. Danach nur noch prüfen, mit Tailoring (Schritt 10).
- **Konto `notfall`:** lokales Konto für die Konsole, bis FreeIPA läuft, und als Notzugang danach. Passwort versiegelt verwahren.
- **Wiederherstellungs-Passphrase:** bleibt auch nach der TPM-Bindung als zweiter LUKS-Schlüssel. Versiegelt verwahren, nicht in der Kickstart-Datei auf dem Server liegen lassen (Datei nach der Installation löschen oder Platzhalter verwenden und die Passphrase an der Konsole eingeben).

## Schritt 4: Nach der Installation

Vor FreeIPA wird die Grundhärtung fertiggestellt und als Ausgangsstand gescannt. Alle Befehle als `notfall` mit `sudo` an der Konsole.

1. **LUKS an das vTPM binden** (PCR 7 = Secure-Boot-Zustand), danach Neustart ohne Passphrase testen:

    ```
    lsblk -f                      # LUKS-Partition finden, z. B. /dev/sda3
    clevis luks bind -d /dev/sda3 tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
    dracut -f && reboot
    ```

    Ändern sich Firmware oder Secure-Boot-Schlüssel, fragt die VM wieder nach der Passphrase. Danach `clevis luks regen -d /dev/sda3 -s 1` ausführen.
2. **Internes Repository** einbinden (`intern-rocky.repo` aus [`update/`](../update/), Kanal `production`), Original-Repos abschalten, `dnf upgrade`.
3. **Firewall:** Standardzone `drop`, Freigaben nur für bekannte Netze:

    ```
    firewall-cmd --set-default-zone=drop
    firewall-cmd --permanent --new-zone=admin
    firewall-cmd --permanent --zone=admin --add-source=10.10.0.0/24
    firewall-cmd --permanent --zone=admin --add-service={ssh,freeipa-4,dns}
    firewall-cmd --permanent --new-zone=clients
    firewall-cmd --permanent --zone=clients --add-source=10.20.0.0/16
    firewall-cmd --permanent --zone=clients --add-service={freeipa-4,dns}
    firewall-cmd --reload
    ```
4. **SSH** in `/etc/ssh/sshd_config.d/00-local.conf` (unter Rocky gilt der erste gefundene Wert, deshalb `00-`):

    ```
    PermitRootLogin no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    GSSAPIAuthentication yes
    AllowGroups wheel admins
    ```

    Bis FreeIPA läuft, meldet sich `notfall` per SSH-Key aus dem Admin-VLAN an. `GSSAPIAuthentication yes` braucht der Kerberos-Login aus Schritt 8; falls das CIS-Profil es abschaltet, ist das eine dokumentierte Abweichung (siehe Abschnitt „Bewusste Abweichungen“).
5. **QEMU Guest Agent:** In `/etc/sysconfig/qemu-ga` müssen `guest-exec*`, `guest-file-*` und `guest-set-user-password` in `BLOCK_RPCS` stehen. Sonst kann der Proxmox-Host Befehle in der VM ausführen.
6. **Prüfen:** `getenforce` ergibt `Enforcing`, `update-crypto-policies --show` zeigt `DEFAULT` (ggf. mit CIS-Unterrichtlinien), `chronyc sources` zeigt beide internen Zeitquellen.
7. **Eigenen Namen auflösbar machen:** `10.20.0.11 ipa1.ipa.intern.example.de ipa1` in `/etc/hosts` (der Installer verlangt es).
8. **Ausgangsscan speichern:**

    ```
    oscap xccdf eval --profile xccdf_org.ssgproject.content_profile_cis \
      --report /root/cis-vor-ipa.html /usr/share/xml/scap/ssg/content/ssg-rl9-ds.xml
    ```

## Schritt 5: Ersten FreeIPA-Server installieren

Der erste Server bekommt CA, DNS und KDC; die Installation dauert etwa 15 bis 20 Minuten.

```
dnf install ipa-server ipa-server-dns ipa-healthcheck

ipa-server-install \
  --domain=ipa.intern.example.de --realm=IPA.INTERN.EXAMPLE.DE \
  --hostname=ipa1.ipa.intern.example.de --ip-address=10.20.0.11 \
  --setup-dns --no-forwarders --auto-reverse \
  --ntp-server=ntp1.intern.example.de --ntp-server=ntp2.intern.example.de
```

- **Passwörter** für `admin` und den Directory Manager fragt der Installer ab. Nicht mit `-a`/`-p` übergeben, sonst stehen sie in der Shell-History. Beide mindestens 20 Zeichen, versiegelt verwahren (z. B. zwei Umschläge im Tresor, Vier-Augen-Prinzip).
- **Bei Fehlern:** `/var/log/ipaserver-install.log` und `/var/log/pki/` prüfen. Häufige Ursachen im Air-gap: Name nicht auflösbar, Zeit nicht synchron.

Prüfen:

```
kinit admin
ipa ping
ipactl status
ipa-healthcheck --failures-only
dig +short SRV _kerberos._udp.ipa.intern.example.de @127.0.0.1
ipa-pkinit-manage status        # muss "enabled" zeigen, Passkeys brauchen anonymes PKINIT
```

## Schritt 6: Replikate aufsetzen

`ipa2` und `ipa3` werden wie `ipa1` nach Schritt 2 bis 4 gebaut (eigene IP, in der Kickstart-Datei als Nameserver `ipa1`) und dann zu vollwertigen Replikaten mit CA und DNS.

```
# auf ipa2: erst einbinden, dann zum Replikat machen
dnf install ipa-server ipa-server-dns ipa-healthcheck
ipa-client-install --domain=ipa.intern.example.de --server=ipa1.ipa.intern.example.de --principal=admin
kinit admin
ipa-replica-install --setup-ca --setup-dns --no-forwarders
```

Nach `ipa3` die Replikationswege zu einem Ring schließen, für Verzeichnis und CA:

```
ipa topologysegment-add domain ipa2-ipa3 --leftnode=ipa2.ipa.intern.example.de --rightnode=ipa3.ipa.intern.example.de
ipa topologysegment-add ca     ipa2-ipa3 --leftnode=ipa2.ipa.intern.example.de --rightnode=ipa3.ipa.intern.example.de
ipa topologysuffix-verify domain
ipa topologysuffix-verify ca
```

- **Rollen notieren:** `ipa config-show | grep -i renewal` (CA-Renewal-Server) und `ipa-crlgen-manage status` (CRL-Erzeugung). Beide Rollen liegen auf einem Server; wird er abgebaut, ziehen die Rollen vorher um.
- **Nameserver:** In `/etc/resolv.conf` jedes Servers steht danach der Server selbst. Clients bekommen alle drei IPA-Server als Nameserver.
- **Ausfalltest:** `ipa1` herunterfahren, von einem anderen Rechner `kinit admin` und `ipa user-find` ausführen, `ipa1` wieder starten, `ipa-healthcheck --failures-only` auf allen drei.

## Schritt 7: FreeIPA härten

Nach der Installation werden persönliche Admin-Konten angelegt, das eingebaute `admin`-Konto zum Notfallkonto gemacht und die offenen Standardregeln geschlossen.

1. **Persönliche Admin-Konten** statt `admin` im Alltag:

    ```
    ipa user-add mmuster --first=Max --last=Muster
    ipa group-add-member admins --users=mmuster
    ```

    Die Anmeldeart (nur Passkey) wird in Schritt 8 umgestellt, sobald der Key registriert ist.
2. **Notfallkonto `admin`:** langes Passwort, versiegelt mit dem Directory-Manager-Passwort. Jede Nutzung wird protokolliert und begründet. Optional zusätzlich ein OTP-Hardware-Token im selben Tresor (`ipa otptoken-add --owner=admin`, dann `ipa user-mod admin --user-auth-type=password --user-auth-type=otp`).
3. **Passwortrichtlinie** für Konten, die noch Passwörter nutzen:

    ```
    ipa pwpolicy-mod --minlength=14 --minclasses=3 --history=24 \
      --maxfail=5 --failinterval=60 --lockouttime=600
    ```
4. **Kerberos-Tickets** auf einen Arbeitstag begrenzen: `ipa krbtpolicy-mod --maxlife=36000 --maxrenew=604800` (10 Stunden, Verlängerung bis 7 Tage).
5. **Anonyme LDAP-Abfragen abschalten**, auf jedem Server einzeln (diese Einstellung repliziert nicht):

    ```
    ldapmodify -x -D "cn=Directory Manager" -W <<'EOF'
    dn: cn=config
    changetype: modify
    replace: nsslapd-allow-anonymous-access
    nsslapd-allow-anonymous-access: rootdse
    EOF
    ```
6. **HBAC-Regel `allow_all` abschalten** – erst, wenn eigene Regeln stehen, sonst sperrst du alle aus:

    ```
    ipa hbacrule-add admins-alle-hosts --hostcat=all --servicecat=all
    ipa hbacrule-add-user admins-alle-hosts --groups=admins
    ipa hbactest --user=mmuster --host=ipa2.ipa.intern.example.de --service=sshd
    ipa hbacrule-disable allow_all
    ```
7. **Healthcheck regelmäßig:** `systemctl enable --now ipa-healthcheck.timer` auf jedem Server. Ergebnisse landen in `/var/log/ipa/healthcheck/` und gehen ins Monitoring.
8. **Backups:** täglich `ipa-backup --data --online` auf einem Replikat, wöchentlich ein volles `ipa-backup` (stoppt die Dienste kurz). Ablage nur auf verschlüsseltem Ziel: Backups enthalten alle Kerberos- und CA-Schlüssel.
9. **Logs zentral sammeln:** `/var/log/krb5kdc.log`, `/var/log/dirsrv/slapd-*/access`, `/var/log/httpd/`, auditd per rsyslog an den internen Log-Server (verlangt das CIS-Profil ohnehin).

## Schritt 8: Admin-Workstations und Passkeys

Admins melden sich an ihrer Workstation mit FIDO2-Key und PIN an und bekommen dabei ein Kerberos-Ticket. Dieses Ticket öffnet ohne weitere Eingabe die Web-UI, SSH auf alle Server und sudo. Ein Passwort haben die Admin-Konten danach nicht mehr.

Der Passkey funktioniert nur an dem Rechner, an dem der Key steckt. Eine direkte Passkey-Anmeldung in der Web-UI gibt es in FreeIPA nicht, der Weg führt immer über das Kerberos-Ticket der Workstation.

1. **Workstation einbinden.** Am besten dokumentiert ist der Weg mit Rocky oder Fedora; Ubuntu ab 24.04 hat das Paket `sssd-passkey` ebenfalls.

    ```
    dnf install ipa-client sssd-passkey fido2-tools
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --principal=admin
    ```
2. **PIN auf jedem Key setzen:** `fido2-token -L` zeigt den Key, `fido2-token -C /dev/hidrawN` setzt die PIN.
3. **PIN global verlangen:** `ipa passkeyconfig-mod --require-user-verification=True`
4. **Keys registrieren**, jeweils Haupt- und Ersatz-Key, an der Workstation mit gestecktem Key:

    ```
    kinit admin
    ipa user-add-passkey mmuster --register
    ```
5. **Anmeldeart umstellen**, erst nach erfolgreichem Test mit dem Key: `ipa user-mod mmuster --user-auth-type=passkey`. Ab dann geht für dieses Konto kein Passwort mehr. `admin` bleibt beim Passwort.
6. **Anmelden:** Am Login-Bildschirm oder an der Konsole Key stecken, PIN eingeben, berühren. Ein neues Ticket in einer laufenden Sitzung:

    ```
    kinit -n @IPA.INTERN.EXAMPLE.DE -c FILE:/tmp/armor.ccache
    kinit -T FILE:/tmp/armor.ccache mmuster
    ```
7. **Web-UI per Ticket:** Firefox per `/etc/firefox/policies/policies.json` so einrichten, dass er Kerberos für `.ipa.intern.example.de` nutzt und `/etc/ipa/ca.crt` als vertrauenswürdig installiert (Richtlinien `Authentication.SPNEGO` und `Certificates.Install`).
8. **SSH per Ticket**, in `~/.ssh/config` oder systemweit:

    ```
    Host *.ipa.intern.example.de *.intern.example.de
        GSSAPIAuthentication yes
        GSSAPIDelegateCredentials yes
    ```

    Die Weitergabe des Tickets braucht sudo auf dem Zielserver (Schritt 9). Wie beim Agent-Forwarding kann root auf dem Zielserver das Ticket nutzen, bis es abläuft; die 10-Stunden-Grenze aus Schritt 7 begrenzt das.

## Schritt 9: Ubuntu-Server als Clients einbinden

Ubuntu-Server holen Benutzer, SSH-Keys, HBAC- und sudo-Regeln über SSSD aus FreeIPA. sudo für Admins läuft über das weitergereichte Kerberos-Ticket und nur dann, wenn es per Passkey entstanden ist.

1. **Voraussetzungen:** Paket `freeipa-client` im internen APT-Mirror, alle drei IPA-Server als Nameserver, chrony auf die internen Zeitquellen.
2. **Einbinden** mit Einmalpasswort statt Admin-Login (gut automatisierbar, z. B. mit Ansible):

    ```
    # auf der Admin-Workstation
    ipa host-add srv01.intern.example.de --random     # gibt ein Einmalpasswort aus
    # auf srv01
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --password='<Einmalpasswort>'
    ```
3. **Hostgruppe und sudo-Regel:**

    ```
    ipa hostgroup-add ubuntu-server
    ipa hostgroup-add-member ubuntu-server --hosts=srv01.intern.example.de
    ipa sudorule-add admins-root --cmdcat=all --runasusercat=all --runasgroupcat=all
    ipa sudorule-add-user admins-root --groups=admins
    ipa sudorule-add-host admins-root --hostgroups=ubuntu-server
    ```
4. **sudo per Passkey-Ticket**, in `/etc/sssd/sssd.conf` im Abschnitt `[domain/ipa.intern.example.de]`:

    ```
    pam_gssapi_services = sudo, sudo-i
    pam_gssapi_indicators_map = sudo:passkey, sudo-i:passkey
    ```

    Dazu als erste `auth`-Zeile in `/etc/pam.d/sudo` und `/etc/pam.d/sudo-i`: `auth sufficient pam_sss_gss.so`, dann `systemctl restart sssd`. Ohne Passkey-Ticket fragt sudo nach einem Passwort, das Admin-Konten nicht haben: sudo wird verweigert. Den Indikatornamen `passkey` beim ersten Server mit `sudo -l` testen.
5. **SSH:** `ipa-client-install` richtet `AuthorizedKeysCommand /usr/bin/sss_ssh_authorizedkeys` und GSSAPI ein. Zusätzlich `PasswordAuthentication no` und `KbdInteractiveAuthentication no` setzen.
6. **Weitere Gruppen** (z. B. Entwickler) bekommen eigene HBAC-Regeln auf eigene Hostgruppen, nicht `admins`.
7. **Servicekonto für Automatisierung:** eigener IPA-Benutzer mit SSH-Key (`ipa user-mod svc-ansible --sshpubkey="$(cat key.pub)"`), sudo nur für die nötigen Befehle, falls ohne Passwort dann per `ipa sudorule-add-option <Regel> --sudooption='!authenticate'` und nur auf dieser Regel.
8. **Lokale Konten:** außer einem Notfallkonto für die Konsole entfernen oder sperren.

## Schritt 10: Abnahme

Die Einführung ist abgeschlossen, wenn der CIS-Scan nur noch die dokumentierten Abweichungen zeigt und jede Zeile der Testmatrix ihr erwartetes Ergebnis liefert.

**CIS-Scan mit Tailoring.** Die Regeln, die FreeIPA zwingend verletzt, werden in einer Tailoring-Datei abgewählt und im Abschnitt „Bewusste Abweichungen“ begründet. Welche das sind, zeigt der erste Scan nach der IPA-Installation (typisch: DNS-Server und Webserver entfernen, ggf. GSSAPI für SSH abschalten).

Die Tailoring-Datei wird nicht von Hand auf dem Server erzeugt, sondern in Git gepflegt: Abweichungen aller IPA-Server stehen in [`tailoring/roles/freeipa-server.yaml`](../tailoring/roles/freeipa-server.yaml), hostspezifische in [`tailoring/hosts/ipa1.yaml`](../tailoring/hosts/ipa1.yaml), die generierte Tabelle für die Abnahme in [`tailoring/reports/ipa1.md`](../tailoring/reports/ipa1.md). Bauen und Installieren der freigegebenen Datei beschreibt [`tailoring/README.md`](../tailoring/README.md) (Englisch), danach:

```
oscap xccdf eval --tailoring-file /etc/scap/tailoring.xml \
  --profile xccdf_org.ssgproject.content_profile_freeipa_server_cis \
  --report /root/cis-abnahme.html /usr/share/xml/scap/ssg/content/ssg-rl9-ds.xml
```

Zeigt der erste Scan weitere Regeln, die FreeIPA nicht erfüllen kann, kommen sie per Review in die YAML-Datei (README, Schritt 2), nicht per lokalem `autotailor`.

Nur prüfen, nicht `--remediate`. Einzelne Befunde von Hand beheben und danach `ipa-healthcheck` laufen lassen: Es meldet auch falsche Dateirechte, die strengere Vorgaben (z. B. `umask 027`) verursachen können.

**Testmatrix**

| Test | Erwartung |
| --- | --- |
| Workstation-Login mit Key und PIN, dann `klist` | Ticket für `mmuster@IPA.INTERN.EXAMPLE.DE` |
| Login von `mmuster` mit Passwort | abgelehnt |
| Web-UI im Firefox der Workstation öffnen | angemeldet ohne Eingabe |
| `ssh srv01`, dann `sudo -i` | keine Abfrage, root-Shell |
| `ssh srv01` per SSH-Key ohne Ticket, dann `sudo -i` | sudo verweigert |
| Entwickler-Konto per SSH auf `ipa1` | abgelehnt (HBAC) |
| `ldapsearch -x -H ldap://ipa1.ipa.intern.example.de -b dc=ipa,dc=intern,dc=example,dc=de` | keine Einträge |
| `ipa1` aus, `kinit` und `ssh srv01` von der Workstation | funktioniert über `ipa2`/`ipa3` |
| Neustart einer IPA-VM | startet ohne Passphrase (vTPM) |
| `ipa-healthcheck --failures-only` auf allen Servern | keine Befunde |
| `ipa-restore` des letzten Backups auf einer isolierten Test-VM | Domäne vollständig, Login möglich |

## Schritt 11: Betrieb

| Aufgabe | Rhythmus | Wie |
| --- | --- | --- |
| Updates | monatlich, Sicherheitsupdates sofort | Snapshot-Kanäle `testing`/`production` und `20-ipa-update.sh` aus [`update/`](../update/), Replikate nacheinander |
| AIDE-Datenbank | nach jedem Update | `aide --check`, dann `aide --update` und neue Datenbank übernehmen |
| Backup-Rücksicherung testen | vierteljährlich | `ipa-restore` auf isolierter Test-VM |
| Zertifikate | monatlich | `getcert list` auf allen Servern; certmonger erneuert automatisch, der Healthcheck meldet Probleme |
| Healthcheck-Ergebnisse | täglich (automatisch) | Monitoring wertet `/var/log/ipa/healthcheck/` aus |
| Admin-Konten und Keys | halbjährlich | Mitglieder von `admins` prüfen, registrierte Passkeys pro Konto abgleichen |
| Notfallkonto | jährlich | Siegel prüfen, Anmeldung testen, Passwort neu setzen und neu versiegeln |

**Verlorener Key:** `ipa user-remove-passkey mmuster <Mapping>` entfernt ihn (Mapping steht in `ipa user-show mmuster --all`). Der Admin arbeitet mit dem Ersatz-Key weiter, ein neuer Ersatz-Key wird registriert.

**Austritt:** `ipa user-disable <Konto>` sperrt sofort auf allen Servern; noch laufende Tickets bleiben bis zum Ablauf (max. 10 Stunden) gültig.

**Audit-Regeln:** Das CIS-Profil macht sie unveränderlich (`-e 2`). Neue Regeln greifen erst nach einem Neustart.

**Notfälle**

- *Ein Replikat defekt:* auf einem gesunden Server `ipa server-del <name>`, VM nach Schritt 2 bis 4 neu bauen, Schritt 6 wiederholen. Nicht auf einen Snapshot zurücksetzen.
- *Alle Server verloren:* neue VM nach Schritt 2 bis 4, `ipa-restore` aus dem letzten vollen Backup, danach Replikate neu aufbauen.
- *Zeitquelle ausgefallen:* chrony hält die Zeit einige Tage ausreichend genau; Alarm im Monitoring, wenn eine Quelle fehlt.
- *Hauptversion (Rocky 9 → 10):* kein In-Place-Upgrade. Neue Replikate auf 10 aufsetzen, Rollen (CA-Renewal, CRL) umziehen, alte Server mit `ipa server-del` entfernen.

## Schritt 12: Anwendungen per LDAP anbinden (GitLab, Artifactory)

GitLab und Artifactory prüfen Anmeldungen gegen das LDAP von FreeIPA. Jede Anwendung hat ein eigenes Bind-Konto und lässt nur Mitglieder ihrer FreeIPA-Gruppe herein. Zunächst nur für Testnutzer.

1. **Gruppen und Testnutzer** (GitLab verlangt eine E-Mail-Adresse):

    ```
    ipa group-add gitlab-users
    ipa group-add artifactory-users
    ipa user-add test1 --first=Test --last=Eins --email=test1@intern.example.de --password
    ipa group-add-member gitlab-users --users=test1
    ipa group-add-member artifactory-users --users=test1
    ```

    Testnutzer kommen nur in diese Gruppen. Wegen der HBAC-Regeln aus Schritt 7 können sie sich an keinem Server anmelden.
2. **Bind-Konto pro Anwendung** (für Artifactory dasselbe mit `uid=artifactory`). Das Ablaufdatum 2038 verhindert, dass das Passwort abläuft:

    ```
    ldapmodify -x -D "cn=Directory Manager" -W <<'EOF'
    dn: uid=gitlab,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de
    changetype: add
    objectclass: account
    objectclass: simplesecurityobject
    uid: gitlab
    userPassword: <langes Zufallspasswort>
    passwordExpirationTime: 20380119031407Z
    nsIdleTimeout: 0
    EOF
    ```
3. **GitLab** in `/etc/gitlab/gitlab.rb`, dann `gitlab-ctl reconfigure` und `gitlab-rake gitlab:ldap:check`. `/etc/ipa/ca.crt` kommt als `ipa-ca.crt` nach `/etc/gitlab/trusted-certs/`.

    ```
    gitlab_rails['ldap_enabled'] = true
    gitlab_rails['ldap_servers'] = {
      'main' => {
        'label' => 'FreeIPA',
        'host' => 'ipa1.ipa.intern.example.de',
        'port' => 636,
        'encryption' => 'simple_tls',
        'verify_certificates' => true,
        'tls_options' => { 'ca_file' => '/etc/gitlab/trusted-certs/ipa-ca.crt' },
        'uid' => 'uid',
        'bind_dn' => 'uid=gitlab,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de',
        'password' => '<Passwort>',
        'base' => 'cn=users,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de',
        'user_filter' => '(memberOf=cn=gitlab-users,cn=groups,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de)',
        'attributes' => { 'username' => ['uid'], 'email' => ['mail'], 'name' => 'cn' },
        'active_directory' => false
      }
    }
    ```

    LDAP-Anmeldung gibt es in allen GitLab-Stufen, die Gruppensynchronisation nur in Premium und Ultimate ([GitLab-Doku](https://docs.gitlab.com/administration/auth/ldap/ldap_synchronization/)). In Free regelt `user_filter`, wer sich anmelden darf; Rechte in GitLab werden von Hand vergeben. Für Git SSH-Keys oder Personal Access Tokens nutzen, nicht das LDAP-Passwort.
4. **Artifactory** unter Authentication Providers → LDAP (Pfad je nach Version), IPA-CA-Zertifikat vorher in den Truststore von Artifactory:

    | Feld | Wert |
    | --- | --- |
    | LDAP URL | `ldaps://ipa1.ipa.intern.example.de:636/dc=ipa,dc=intern,dc=example,dc=de` |
    | Search Filter | `(&(uid={0})(memberOf=cn=artifactory-users,cn=groups,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de))` |
    | Search Base | `cn=users,cn=accounts` |
    | Manager DN | `uid=artifactory,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de` |
    | Email Attribute | `mail` |

    LDAP-Gruppen übernimmt nur Artifactory Pro, nicht OSS. Mit Pro: Gruppen-Basis `cn=groups,cn=accounts`, Mitglieds-Attribut `member`, Name `cn`, Gruppennamen nur in Kleinbuchstaben ([JFrog-Doku](https://docs.jfrog.com/administration/reference/ldap)).
5. **Ausfallsicherheit:** Beide Anwendungen fragen hier nur `ipa1`. Zweiten Server (`ipa2`) eintragen, soweit die Anwendung das unterstützt.
6. **Passkey-Admins** haben kein Passwort und können sich per LDAP nicht anmelden. Für GitLab und Artifactory bekommen sie eigene Konten mit Passwort.

## Schritt 13: Proxmox per LDAP anbinden

Proxmox bekommt einen LDAP-Realm `ipa`, der Benutzer und Gruppen aus FreeIPA synchronisiert; Rechte in Proxmox hängen an den FreeIPA-Gruppen. Weil die IPA-VMs selbst auf Proxmox laufen, bleibt `root@pam` als Notzugang erhalten: Fällt FreeIPA aus, geht der LDAP-Login nicht mehr.

1. **Gruppen und Bind-Konto in FreeIPA:** Gruppen `proxmox-admins` und `proxmox-operators` anlegen, Bind-Konto `uid=proxmox,cn=sysaccounts,cn=etc,…` wie in Schritt 12.
2. **Eigene Proxmox-Konten für Passkey-Admins:** Passkey-Konten haben kein Passwort und können sich per LDAP nicht anmelden. Admins bekommen deshalb ein zweites FreeIPA-Konto mit Passwort (z. B. `mmuster-pve`) nur in den Proxmox-Gruppen und sichern es in Proxmox mit WebAuthn (FIDO2-Key) als zweitem Faktor ab (Punkt 6).
3. **IPA-CA auf die Proxmox-Knoten:** `/etc/ipa/ca.crt` von einem IPA-Server nach `/etc/pve/priv/ipa-ca.crt` kopieren. Das Clusterdateisystem verteilt die Datei auf alle Knoten.
4. **Realm anlegen** (auf einem Knoten, gilt für den ganzen Cluster):

    ```
    BASE=dc=ipa,dc=intern,dc=example,dc=de
    pveum realm add ipa --type ldap \
      --server1 ipa1.ipa.intern.example.de --server2 ipa2.ipa.intern.example.de \
      --port 636 --mode ldaps --verify 1 --capath /etc/pve/priv/ipa-ca.crt \
      --base_dn cn=users,cn=accounts,$BASE --user_attr uid \
      --bind_dn uid=proxmox,cn=sysaccounts,cn=etc,$BASE --password '<Passwort>' \
      --filter "(|(memberOf=cn=proxmox-admins,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-operators,cn=groups,cn=accounts,$BASE))" \
      --group_dn cn=groups,cn=accounts,$BASE --group_name_attr cn \
      --group_filter '(|(cn=proxmox-admins)(cn=proxmox-operators))' \
      --sync_attributes email=mail,firstname=givenName,lastname=sn \
      --sync-defaults-options 'scope=both,enable-new=1,remove-vanished=acl;entry;properties'
    ```
5. **Synchronisieren und Rechte vergeben.** Proxmox hängt an synchronisierte Gruppen den Realm-Namen an (`proxmox-admins-ipa`):

    ```
    pveum realm sync ipa --dry-run 1      # erst ansehen
    pveum realm sync ipa
    pveum acl modify / --groups proxmox-admins-ipa --roles Administrator
    pveum acl modify /vms --groups proxmox-operators-ipa --roles PVEVMUser
    ```

    Danach unter Rechenzentrum → Berechtigungen → Realms einen regelmäßigen Sync-Job einrichten (z. B. stündlich), damit gesperrte FreeIPA-Konten auch in Proxmox verschwinden.
6. **Zweiter Faktor:** Unter Rechenzentrum → Optionen die WebAuthn-Einstellungen setzen (ID = Name, unter dem die Proxmox-Oberfläche aufgerufen wird). Jeder Admin registriert danach seinen Key unter Rechenzentrum → Berechtigungen → Zwei-Faktor.
7. **Notzugang `root@pam`:** langes Passwort plus WebAuthn, versiegelt wie das FreeIPA-Notfallkonto. Ein Login prüfen, während alle IPA-Server aus sind.
8. **Testen:** Anmeldung als `mmuster-pve@ipa` mit Passwort und Key; ein FreeIPA-Konto außerhalb der Proxmox-Gruppen wird abgelehnt; nach `ipa user-disable mmuster-pve` und Sync ist kein Login mehr möglich.

Die Proxmox-Oberfläche (Port 8006) ist nur aus dem Admin-VLAN erreichbar. Anders als bei FreeIPA geht das hier per Firewall, weil keine Clients darauf zugreifen müssen.

## Bewusste Abweichungen und offene Punkte

FreeIPA ist selbst DNS-, Web- und LDAP-Server und verletzt damit einige CIS-Regeln zwangsläufig. Jede Abweichung steht hier mit Grund und Ausgleich; diese Tabelle gehört zur Abnahme.

| CIS-Regel (sinngemäß) | Grund | Ausgleich |
| --- | --- | --- |
| DNS-Server nicht installieren (`bind`) | Integriertes DNS von FreeIPA | Nur aus bekannten Netzen erreichbar, keine Weiterleitung nach außen |
| Webserver nicht installieren (`httpd`) | API und Web-UI von FreeIPA | Firewall auf bekannte Netze, Admin-Konten nur per Passkey |
| LDAP-Server nicht betreiben | Verzeichnis von FreeIPA (389-DS) | Anonyme Abfragen aus, LDAPS, Rechte über RBAC |
| GSSAPI für SSH abschalten (falls im Profil) | Kerberos-Single-Sign-on der Admins | Tickets max. 10 Stunden, nur per Passkey ausgestellt |

**Offen und beim ersten Aufbau zu prüfen**

- [ ] Indikatorname `passkey` in `pam_gssapi_indicators_map` mit `sudo -l` bestätigen (Schritt 9).
- [ ] Passkey-Login am grafischen Login-Bildschirm der gewählten Workstation-Distribution testen; für Rocky/Fedora ist der Weg dokumentiert, für Ubuntu weniger.
- [ ] Erste IPA-Installation auf einer CIS-gehärteten VM beobachten (`noexec` auf `/tmp`, `umask`) und Befunde hier nachtragen.
- [ ] Voreinstellung von `BLOCK_RPCS` des QEMU Guest Agent unter Rocky prüfen (Schritt 4).
- [ ] Clientseitige Verschlüsselung der Proxmox-Backups einrichten, Schlüssel offline verwahren (Schritt 2).
- [ ] Optionsnamen von `pveum realm add` gegen `man pveum` der eingesetzten Proxmox-Version prüfen (Schritt 13).

## Quellen

- [Red Hat: Passkey-Authentifizierung in IdM (RHEL 10)](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/html/managing_idm_users_groups_hosts_and_access_control_rules/enabling-passkey-authentication-in-idm-environment)
- [Red Hat: GSSAPI für sudo und Authentifizierungsindikatoren](https://docs.redhat.com/zh-cn/documentation/Red_Hat_Enterprise_Linux/10/html/managing_idm_users_groups_hosts_and_access_control_rules/enabling-gssapi-authentication-and-enforcing-kerberos-authentication-indicators-for-sudo-on-an-idm-client)
- [FreeIPA 4.11 Release Notes (Passkey, Grenzen der Web-UI)](https://www.freeipa.org/release-notes/4-11-0-beta.html)
- [Red Hat: SCAP-Security-Guide-Profile in RHEL 9](https://docs.redhat.com/ja/documentation/red_hat_enterprise_linux/9/html/security_hardening/scap-security-guide-profiles-supported-in-rhel-9_scanning-the-system-for-configuration-compliance-and-vulnerabilities)
- [CIS-Härtung von Rocky Linux 9 mit OpenSCAP](https://mtask.github.io/2023/09/09/cis-openscap-rl9.html)
- [Ubuntu-Paket sssd-passkey](https://packages.ubuntu.com/oracular/sssd-passkey)
- [GitLab: LDAP-Synchronisation](https://docs.gitlab.com/administration/auth/ldap/ldap_synchronization/)
- [JFrog: LDAP](https://docs.jfrog.com/administration/reference/ldap)
