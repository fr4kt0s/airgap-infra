# FreeIPA im Air-gapped-Netz aktualisieren

Ablauf in sechs Schritten. Die Skripte decken die Schritte 3, 4 und 6 ab.

## Voraussetzungen

- Mindestens **zwei FreeIPA-Replikate** (Rocky Linux 9), damit während des Updates immer einer läuft.
- Ein **Test-IPA** (z. B. Klon eines Replikats in einem isolierten Netz oder eigene Test-Domäne).
- Ein **interner Repo-Server** mit Webserver (nginx/Apache), der `$WEBROOT` ausliefert.
- Interne **Zeitquelle** (NTP aus GPS/DCF77), chrony auf allen IPA-Servern.
- Auf den IPA-Servern: `ipa-healthcheck` und `dnf-utils` (für `needs-restarting`).

## 1. Außen: Rocky-Repos spiegeln

Auf der Internet-Seite einen Rocky-Mirror von BaseOS und AppStream pflegen, z. B. in
MirrorHub als rsync- oder wget-Repository (Quelle: ein offizieller Rocky-Mirror,
Pfad `9/BaseOS/x86_64/os/` und `9/AppStream/x86_64/os/`).

Ohne MirrorHub geht es auch mit:

```sh
dnf reposync --repoid=baseos --repoid=appstream --download-metadata --gpgcheck -p /mirror/rocky/9
```

## 2. Schleuse

Export über das Transfermedium nach eurem Schleusenprozess, Import auf der
internen Seite nach `$MIRROR` (der Importer prüft Hashes und Signatur des Exports).

## 3. Snapshot anlegen und prüfen (Repo-Server)

```sh
./10-repo-snapshot.sh create      # friert den Stand ein, prüft alle RPM-Signaturen, testing -> neuer Snapshot
./10-repo-snapshot.sh list
```

Einstellungen über Umgebungsvariablen oben im Skript (`MIRROR`, `WEBROOT`, `GPGKEYS`,
`RELEASES`, `KEEP`). Der Rocky-Schlüssel muss auf der internen Seite liegen; seinen
Fingerabdruck einmalig gegen die Rocky-Webseite prüfen, bevor er durch die Schleuse geht.

## 4. Testen

Auf dem Test-IPA:

```sh
echo testing > /etc/dnf/vars/repochannel
./20-ipa-update.sh --check
./20-ipa-update.sh --reboot
```

Danach von Hand: `kinit admin`, SSH-Login eines Testbenutzers auf einem Ubuntu-Client,
`sudo -l`, Web-UI-Anmeldung, `ipa-healthcheck --failures-only`.

## 5. Freigeben (Repo-Server)

```sh
./10-repo-snapshot.sh promote     # production -> Stand von testing
```

## 6. Produktiv aktualisieren – Replikate nacheinander

Einmalig auf jedem Server: `intern-rocky.repo` nach `/etc/yum.repos.d/`,
`echo production > /etc/dnf/vars/repochannel`, Original-Repos abschalten.

Dann pro Replikat:

```sh
./20-ipa-update.sh --check
./20-ipa-update.sh --reboot
# nach dem Neustart:
ipactl status && ipa-healthcheck --failures-only
```

Erst wenn ein Server sauber läuft (Healthcheck ohne Befund, Replikation ok),
das nächste Replikat aktualisieren. Den Server mit der Rolle *CA renewal master*
(`ipa config-show | grep -i renewal`) als letzten aktualisieren.

## Rollback

- **Repo:** `./10-repo-snapshot.sh rollback <älterer Snapshot>` – verhindert, dass weitere Server den Stand bekommen.
- **Server:** `dnf history undo` ist bei IPA nicht verlässlich, weil `ipa-server-upgrade`
  das Datenschema bereits geändert hat. Stattdessen: VM-Snapshot zurück, `ipa-restore`
  aus dem Backup oder das Replikat aus den übrigen neu aufsetzen
  (`ipa server-del`, neu installieren, `ipa-replica-install`).

## Rhythmus

- Regulär monatlich, Sicherheitsupdates für IPA, Kerberos, 389-DS, OpenSSL zeitnah.
- Wechsel der Hauptversion (Rocky 9 → 10): kein In-Place-Update. Neues Replikat auf 10
  aufsetzen, Rollen übertragen, alte Server mit `ipa server-del` entfernen.

## Ubuntu-Clients

Gleiches Prinzip mit einem internen APT-Mirror (MirrorHub/debmirror) und Kanälen;
`sssd` und `freeipa-client` kommen aus dem Ubuntu-Mirror.
