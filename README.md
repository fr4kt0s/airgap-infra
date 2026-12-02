# airgap-infra

Guides and scripts for an air-gapped infrastructure: FreeIPA on Rocky Linux 9, Proxmox VE / PBS, hardened Ubuntu Server 26.04 with GitLab and Artifactory, CIS Level 2 hardening, FIDO2 passkey login for admins, OpenSCAP scans with tailoring as code, and update tooling with `testing` / `production` channels.

## Contents

### FreeIPA

| Path | Contents |
| --- | --- |
| [`docs/freeipa-airgap-rollout-en.md`](docs/freeipa-airgap-rollout-en.md) | FreeIPA rollout guide (13 steps) incl. VM hardening, passkeys, LDAP for GitLab/Artifactory/Proxmox, acceptance and operations |
| [`docs/openldap-vs-freeipa-en.md`](docs/openldap-vs-freeipa-en.md) | Comparison of OpenLDAP and FreeIPA for this environment, with sources; answers whether an early migration to FreeIPA pays off and outlines the migration path |
| [`update/README.md`](update/README.md) | Update tooling for FreeIPA: repository snapshots with `testing`/`production` channels (`10-repo-snapshot.sh`), per-server update with pre-checks and backup (`20-ipa-update.sh`), repo file `intern-rocky.repo` |
| [`prompts/generate-freeipa-airgap-guide.md`](prompts/generate-freeipa-airgap-guide.md) | English prompt that generates the guide and the update tooling |

### Proxmox VE / PBS

| Path | Contents |
| --- | --- |
| [`docs/proxmox-airgap-rollout-en.md`](docs/proxmox-airgap-rollout-en.md) | Proxmox VE 9.2 / PBS rollout guide |
| [`update-proxmox/README.md`](update-proxmox/README.md) | Update tooling: verified mirror snapshots with channels, rolling node update with maintenance mode and Ceph checks |
| [`prompts/generate-proxmox-airgap-guide.md`](prompts/generate-proxmox-airgap-guide.md) | English prompt for the guide and its update tooling |

### Ubuntu Server

| Path | Contents |
| --- | --- |
| [`docs/ubuntu-hardening-en.md`](docs/ubuntu-hardening-en.md) | Hardening Ubuntu Server 26.04 (CIS L2) with GitLab and Artifactory as containers; Podman rootless, Docker rootful and Docker rootless as variants |
| [`update-ubuntu/README.md`](update-ubuntu/README.md) | Update tooling: verified Ubuntu and Docker CE mirror snapshots with channels, host update with pre-checks, reboot and post-checks |
| [`prompts/generate-ubuntu-hardening-guide.md`](prompts/generate-ubuntu-hardening-guide.md) | English prompt for the guide |
| [`docs/jumphost-airgap-en.md`](docs/jumphost-airgap-en.md) | Jump host (bastion) on hardened Ubuntu 26.04 for the Proxmox VE/PBS web UIs and admin SSH: SSH relay with `ProxyJump` and SOCKS tunnel (WebAuthn keeps working), passkey MFA enforced by the FreeIPA KDC, three firewall layers, per-user connection log, tailoring role `jumphost`; step 12 emergency access (break-glass) via the out-of-band network |
| [`jumphost/README.md`](jumphost/README.md) | Unattended installation of a self-contained jump host (no FreeIPA): one config file → Ubuntu autoinstall seed ISO with partitioning, hardening, FIDO2-only SSH, nftables and auditd |

### OpenSCAP

| Path | Contents |
| --- | --- |
| [`docs/openscap-airgap-tutorial-en.md`](docs/openscap-airgap-tutorial-en.md) | Tutorial: compliance and vulnerability scans, reports, tailoring, getting SSG/OVAL content into the air gap |
| [`scap/README.md`](scap/README.md) | SCAP tooling: fetch and verify content bundles outside, import with `testing`/`production` channels, host scan script with systemd timer and Checkmk check |
| [`tailoring/README.md`](tailoring/README.md) | Tailoring as code: deviations per role and host in YAML with justification and review dates, generated auditor reports, CI checks and signed releases; roles FreeIPA (example host `ipa1`), Ubuntu app servers (`apps1`), jump hosts (`jump1`), Proxmox VE and PBS (the last four provisional) |

### Network devices

| Path | Contents |
| --- | --- |
| [`docs/oxidized-airgap-en.md`](docs/oxidized-airgap-en.md) | Configuration backup of switches and firewalls with Oxidized on a hardened VM: SSH keys only, history in GitLab, rule checks, Checkmk |
| [`oxidized/README.md`](oxidized/README.md) | Oxidized tooling: configuration and Quadlet unit, rule check with YAML rules and expiring exceptions, systemd timer, Checkmk local check, offline tests |

### General

| Path | Contents |
| --- | --- |
| [`SECURITY.md`](SECURITY.md) | How to report security issues |
| [`.github/workflows/`](.github/workflows/) | CI: ShellCheck, gitleaks, the Oxidized tests and the jump host seed tests on every push and PR; tailoring checks on changes to `tailoring/` and weekly for overdue reviews |

## Status

Guides and scripts are not yet tested on real systems. Per area:

| Area | Tested |
| --- | --- |
| FreeIPA ([`update/`](update/)) | Snapshot script against a mock repository, update script for syntax only; open items at the end of the guide. |
| Proxmox ([`update-proxmox/`](update-proxmox/README.md#tested)) | Mirror script against a GPG-signed mock repository, node update script with stub commands. Not yet run on a real cluster. |
| SCAP ([`scap/`](scap/README.md#tested)) | Local web server instead of the internet and a stub in place of `oscap`. Not yet run against real SSG content. |
| Tailoring ([`tailoring/`](tailoring/README.md)) | CI builds every target against the pinned SSG release and verifies it with `oscap`; the deviations are examples, Ubuntu and Proxmox lists are provisional until the first real scans. |
| Ubuntu ([`update-ubuntu/`](update-ubuntu/README.md#tested)) | Mirror script against GPG-signed mock Ubuntu and Docker CE repositories, host update script with stub commands. Not yet run on a real host. |
| Jump host ([`jumphost/`](jumphost/README.md#tested)) | Seed build tested in CI: autoinstall schema, `nft -c`, `sshd -t`, rejection of wrong input; tailoring role built and checked. Not yet installed on a real VM; open items at the end of the guide. |
| Oxidized ([`oxidized/`](oxidized/README.md#tested)) | Rule check, wrapper and Checkmk check against mock configurations, a local git repository and a stand-in API (runs in CI). Not yet run with a real Oxidized instance or devices. |

All names, networks and paths are examples (`ipa.intern.example.de`, `10.10.0.0/24`, …) and must be adapted. Real site data (host names, IP plans, keys, keytabs, scan results) does not belong in this repository; CI runs ShellCheck and a gitleaks secret scan on every push.
