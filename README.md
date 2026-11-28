# freeipa-airgap

FreeIPA in einem Air-gapped-Netz einführen und betreiben: Rocky Linux 9 auf Proxmox, CIS-Level-2-Härtung, Admin-Anmeldung per FIDO2-Passkey, Ubuntu-Server als Clients, GitLab, Artifactory und Proxmox per LDAP.

## Inhalt

| Pfad | Inhalt |
| --- | --- |
| [`docs/freeipa-einfuehrung-airgap.md`](docs/freeipa-einfuehrung-airgap.md) | Schritt-für-Schritt-Anleitung (13 Schritte) inkl. VM-Härtung, Abnahme und Betrieb |
| [`update/README.md`](update/README.md) | Update-Szenario für FreeIPA im Air-gapped-Netz |
| [`update/10-repo-snapshot.sh`](update/10-repo-snapshot.sh) | Interner Repo-Server: Snapshots anlegen, RPM-Signaturen prüfen, Kanäle `testing`/`production` umschalten |
| [`update/20-ipa-update.sh`](update/20-ipa-update.sh) | IPA-Server: Vorprüfung, Backup, Update, Nachprüfung (ein Server pro Lauf) |
| [`update/intern-rocky.repo`](update/intern-rocky.repo) | Repo-Datei für die IPA-Server mit Kanalauswahl über `/etc/dnf/vars/repochannel` |

## Status

Die Anleitung und die Skripte sind noch nicht auf echten Systemen getestet. `10-repo-snapshot.sh` wurde mit einem nachgebauten Repository geprüft, `20-ipa-update.sh` nur auf Syntax. Offene Prüfpunkte stehen am Ende der Anleitung.

Alle Namen, Netze und Pfade sind Beispielwerte (`ipa.intern.example.de`, `10.10.0.0/24`, …) und müssen angepasst werden.
