# freeipa-airgap

FreeIPA in einem Air-gapped-Netz einführen und betreiben: Rocky Linux 9 auf Proxmox, CIS-Level-2-Härtung, Admin-Anmeldung per FIDO2-Passkey, Ubuntu-Server als Clients, GitLab, Artifactory und Proxmox per LDAP.

*Rolling out and running FreeIPA in an air-gapped network: Rocky Linux 9 on Proxmox, CIS Level 2 hardening, FIDO2 passkey login for admins, Ubuntu servers as clients, GitLab, Artifactory and Proxmox via LDAP.*

## Inhalt / Contents

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`docs/freeipa-einfuehrung-airgap.md`](docs/freeipa-einfuehrung-airgap.md) | Anleitung (Deutsch, 13 Schritte) inkl. VM-Härtung, Abnahme und Betrieb |
| [`docs/freeipa-airgap-rollout-en.md`](docs/freeipa-airgap-rollout-en.md) | The same guide in English |
| [`docs/proxmox-einfuehrung-airgap.md`](docs/proxmox-einfuehrung-airgap.md) | Proxmox-VE-9.2-/PBS-Anleitung für dieselbe Air-gapped-Umgebung (Deutsch) |
| [`docs/proxmox-airgap-rollout-en.md`](docs/proxmox-airgap-rollout-en.md) | Proxmox VE 9.2 / PBS rollout guide for the same air-gapped environment (English) |
| [`docs/ubuntu-hardening-en.md`](docs/ubuntu-hardening-en.md) | Hardening Ubuntu Server 26.04 (CIS L2) with GitLab and Artifactory as containers; Podman rootless, Docker rootful and Docker rootless as variants (English) |
| [`prompts/generate-freeipa-airgap-guide.md`](prompts/generate-freeipa-airgap-guide.md) | English prompt that generates this guide (and the update tooling) |
| [`prompts/generate-proxmox-airgap-guide.md`](prompts/generate-proxmox-airgap-guide.md) | English prompt for the matching Proxmox VE / PBS rollout guide in the same air-gapped environment (and its update tooling) |
| [`update-proxmox/README.md`](update-proxmox/README.md) | Update tooling for Proxmox VE / PBS: verified mirror snapshots with channels, rolling node update with maintenance mode and Ceph checks |
| [`update-ubuntu/README.md`](update-ubuntu/README.md) | Update tooling for Ubuntu 26.04 hosts: verified Ubuntu and Docker CE mirror snapshots with channels, host update with pre-checks, reboot and post-checks |
| [`prompts/generate-ubuntu-hardening-guide.md`](prompts/generate-ubuntu-hardening-guide.md) | English prompt for hardening Ubuntu Server 26.04 with containerized GitLab/Artifactory (three runtime variants) |
| [`docs/openscap-airgap-tutorial-en.md`](docs/openscap-airgap-tutorial-en.md) | OpenSCAP tutorial: compliance and vulnerability scans, reports, tailoring, getting SSG/OVAL content into the air gap (English) |
| [`tailoring/README.md`](tailoring/README.md) | OpenSCAP tailoring as code: deviations per role and host in YAML with justification, review dates, generated reports, CI checks and signed releases; example FreeIPA server `ipa1` (English) |
| [`scap/README.md`](scap/README.md) | SCAP tooling: fetch/verify content bundles outside, import with `testing`/`production` channels, host scan script with systemd timer and Checkmk check |
| [`update/README.md`](update/README.md) | Update-Szenario für FreeIPA im Air-gapped-Netz |
| [`update/10-repo-snapshot.sh`](update/10-repo-snapshot.sh) | Interner Repo-Server: Snapshots anlegen, RPM-Signaturen prüfen, Kanäle `testing`/`production` umschalten |
| [`update/20-ipa-update.sh`](update/20-ipa-update.sh) | IPA-Server: Vorprüfung, Backup, Update, Nachprüfung (ein Server pro Lauf) |
| [`update/intern-rocky.repo`](update/intern-rocky.repo) | Repo-Datei für die IPA-Server mit Kanalauswahl über `/etc/dnf/vars/repochannel` |
| [`scap/README.md`](scap/README.md) | SCAP tooling for the air-gapped network: fetch/import content, scheduled `oscap` scans, Checkmk status check |
| [`SECURITY.md`](SECURITY.md) | Meldung von Sicherheitslücken / How to report security issues |

## Status

Die Anleitung und die Skripte sind noch nicht auf echten Systemen getestet. `10-repo-snapshot.sh` wurde mit einem nachgebauten Repository geprüft, `20-ipa-update.sh` nur auf Syntax. Offene Prüfpunkte stehen am Ende der Anleitung.

*Not yet tested on real systems. `10-repo-snapshot.sh` was tested against a mock repository, `20-ipa-update.sh` only for syntax. Open items are listed at the end of the guide.*

Alle Namen, Netze und Pfade sind Beispielwerte (`ipa.intern.example.de`, `10.10.0.0/24`, …) und müssen angepasst werden. Echte Standortdaten (Hostnamen, IP-Pläne, Schlüssel, Keytabs, Scan-Ergebnisse) gehören nicht in dieses Repository; CI prüft jeden Push per ShellCheck und gitleaks.

*All names, networks and paths are examples. Never commit real site data; CI runs ShellCheck and a gitleaks secret scan on every push.*
