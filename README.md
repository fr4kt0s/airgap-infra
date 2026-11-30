# airgap-infra

Anleitungen und Skripte für eine Air-gapped-Infrastruktur: FreeIPA auf Rocky Linux 9, Proxmox VE / PBS, gehärtete Ubuntu-Server 26.04 mit GitLab und Artifactory, CIS-Level-2-Härtung, Admin-Anmeldung per FIDO2-Passkey, OpenSCAP-Scans mit Tailoring als Code und Update-Werkzeuge mit `testing`-/`production`-Kanälen.

*Guides and scripts for an air-gapped infrastructure: FreeIPA on Rocky Linux 9, Proxmox VE / PBS, hardened Ubuntu Server 26.04 with GitLab and Artifactory, CIS Level 2 hardening, FIDO2 passkey login for admins, OpenSCAP scans with tailoring as code, and update tooling with `testing` / `production` channels.*

## Inhalt / Contents

### FreeIPA

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`docs/freeipa-einfuehrung-airgap.md`](docs/freeipa-einfuehrung-airgap.md) | Anleitung (Deutsch, 13 Schritte) inkl. VM-Härtung, Abnahme und Betrieb |
| [`docs/freeipa-airgap-rollout-en.md`](docs/freeipa-airgap-rollout-en.md) | The same guide in English |
| [`update/README.md`](update/README.md) | Update-Szenario für FreeIPA: Repo-Snapshots mit Kanälen `testing`/`production` (`10-repo-snapshot.sh`), Update je Server mit Vorprüfung und Backup (`20-ipa-update.sh`), Repo-Datei `intern-rocky.repo` |
| [`prompts/generate-freeipa-airgap-guide.md`](prompts/generate-freeipa-airgap-guide.md) | English prompt that generates the guide and the update tooling |

### Proxmox VE / PBS

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`docs/proxmox-einfuehrung-airgap.md`](docs/proxmox-einfuehrung-airgap.md) | Proxmox-VE-9.2-/PBS-Anleitung für dieselbe Umgebung (Deutsch) |
| [`docs/proxmox-airgap-rollout-en.md`](docs/proxmox-airgap-rollout-en.md) | Proxmox VE 9.2 / PBS rollout guide (English) |
| [`update-proxmox/README.md`](update-proxmox/README.md) | Update tooling: verified mirror snapshots with channels, rolling node update with maintenance mode and Ceph checks |
| [`prompts/generate-proxmox-airgap-guide.md`](prompts/generate-proxmox-airgap-guide.md) | English prompt for the guide and its update tooling |

### Ubuntu Server

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`docs/ubuntu-hardening-en.md`](docs/ubuntu-hardening-en.md) | Hardening Ubuntu Server 26.04 (CIS L2) with GitLab and Artifactory as containers; Podman rootless, Docker rootful and Docker rootless as variants (English) |
| [`update-ubuntu/README.md`](update-ubuntu/README.md) | Update tooling: verified Ubuntu and Docker CE mirror snapshots with channels, host update with pre-checks, reboot and post-checks |
| [`prompts/generate-ubuntu-hardening-guide.md`](prompts/generate-ubuntu-hardening-guide.md) | English prompt for the guide |

### OpenSCAP

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`docs/openscap-airgap-tutorial-en.md`](docs/openscap-airgap-tutorial-en.md) | Tutorial: compliance and vulnerability scans, reports, tailoring, getting SSG/OVAL content into the air gap (English) |
| [`scap/README.md`](scap/README.md) | SCAP tooling: fetch and verify content bundles outside, import with `testing`/`production` channels, host scan script with systemd timer and Checkmk check |
| [`tailoring/README.md`](tailoring/README.md) | Tailoring as code: deviations per role and host in YAML with justification and review dates, generated auditor reports, CI checks and signed releases; roles FreeIPA (example host `ipa1`), Ubuntu app servers (`apps1`), Proxmox VE and PBS (the last three provisional) |

### Allgemein / General

| Pfad / Path | Inhalt / Contents |
| --- | --- |
| [`SECURITY.md`](SECURITY.md) | Meldung von Sicherheitslücken / How to report security issues |
| [`.github/workflows/`](.github/workflows/) | CI: ShellCheck and gitleaks on every push and PR; tailoring checks on changes to `tailoring/` and weekly for overdue reviews |

## Status

Die Anleitungen und Skripte sind noch nicht auf echten Systemen getestet. Stand je Bereich:

*Guides and scripts are not yet tested on real systems. Per area:*

| Bereich / Area | Geprüft / Tested |
| --- | --- |
| FreeIPA ([`update/`](update/)) | `10-repo-snapshot.sh` gegen ein nachgebautes Repository, `20-ipa-update.sh` nur auf Syntax. Offene Prüfpunkte stehen am Ende der Anleitung. *Snapshot script against a mock repository, update script for syntax only; open items at the end of the guide.* |
| Proxmox ([`update-proxmox/`](update-proxmox/README.md#tested)) | Mirror script against a GPG-signed mock repository, node update script with stub commands. Not yet run on a real cluster. |
| SCAP ([`scap/`](scap/README.md#tested)) | Local web server instead of the internet and a stub in place of `oscap`. Not yet run against real SSG content. |
| Tailoring ([`tailoring/`](tailoring/README.md)) | CI builds every target against the pinned SSG release and verifies it with `oscap`; the deviations are examples, Ubuntu and Proxmox lists are provisional until the first real scans. |
| Ubuntu ([`update-ubuntu/`](update-ubuntu/README.md#tested)) | Mirror script against GPG-signed mock Ubuntu and Docker CE repositories, host update script with stub commands. Not yet run on a real host. |

Alle Namen, Netze und Pfade sind Beispielwerte (`ipa.intern.example.de`, `10.10.0.0/24`, …) und müssen angepasst werden. Echte Standortdaten (Hostnamen, IP-Pläne, Schlüssel, Keytabs, Scan-Ergebnisse) gehören nicht in dieses Repository; CI prüft jeden Push per ShellCheck und gitleaks.

*All names, networks and paths are examples. Never commit real site data; CI runs ShellCheck and a gitleaks secret scan on every push.*
