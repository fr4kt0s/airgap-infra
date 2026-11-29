# Prompt: generate the Ubuntu Server hardening guide

Paste the prompt below into Claude (or another capable model with web search). Adjust the values in the `<environment>` and `<decisions>` blocks first. If you leave a decision as `ASK`, the model asks you before writing.

This prompt belongs to the same air-gapped environment as [`generate-freeipa-airgap-guide.md`](generate-freeipa-airgap-guide.md) and [`generate-proxmox-airgap-guide.md`](generate-proxmox-airgap-guide.md): the Ubuntu servers run as VMs on the Proxmox cluster and are FreeIPA clients.

---

```
You are a senior Linux security engineer. Write a step-by-step guide for hardening an Ubuntu Server to the maximum practical level while it runs several containerized services. The guide is for experienced sysadmins who will follow it to build production systems.

<environment>
- Network: fully air-gapped. Packages come from an internal Ubuntu mirror (and an internal Docker CE mirror) with snapshot channels "testing" and "production". Container images reach the network only through the controlled transfer process.
- Platform: VMs on the Proxmox VE cluster (UEFI, Secure Boot, virtio), backed up by Proxmox Backup Server with client-side encryption.
- Identity: the servers are FreeIPA clients (SSSD, HBAC, sudo rules, SSH keys from FreeIPA, certificates from the FreeIPA CA via certmonger). Admins use FIDO2 passkeys on Linux workstations and reach servers with Kerberos tickets.
- Time: two internal NTP sources.
- Monitoring and logging: Checkmk, central rsyslog server.
- Services on the hardened host: GitLab (CE/EE) and JFrog Artifactory (OSS/Pro), both as containers, Artifactory with a PostgreSQL container.
- Example values to use consistently: host apps1.intern.example.de with admin IP 10.20.1.10, service IPs 10.20.1.11 (gitlab.intern.example.de) and 10.20.1.12 (artifactory.intern.example.de) on the same NIC, admin VLAN 10.10.0.0/24, server network 10.20.0.0/16, FreeIPA ipa1–ipa3.ipa.intern.example.de (10.20.0.11–13), internal mirror repo.intern.example.de, Checkmk server 10.10.0.60, log server log.intern.example.de.
</environment>

<decisions>
- Ubuntu release: 26.04 LTS.   [or ASK: 26.04 / 24.04 / both]
- Hardening baseline: CIS Level 2 Server via OpenSCAP (scap-security-guide content), scan and tailoring; remediation only before the services are installed.   [or ASK: CIS L2 via OpenSCAP / DISA STIG / Ubuntu Pro USG]
- Disk encryption: none (Proxmox VM; data at rest protected by the platform and encrypted backups).   [or ASK]
- Container runtime: describe all three as variants with a comparison table and a recommendation: Podman rootless (Quadlet), Docker rootful, Docker rootless.   [or ASK: one of them]
- Applications: GitLab and Artifactory as containers with data on separate volumes, TLS certificates from the FreeIPA CA.   [or ASK: containers / native packages / mixed]
- sudo: Ubuntu 26.04 ships sudo-rs, which does not read sudo rules from SSSD. Describe both variants: switch to sudo.ws to keep central FreeIPA sudo rules (recommended) or keep sudo-rs with local sudoers files from configuration management.   [or ASK]
</decisions>

<rules for trade-offs>
Wherever a choice trades security against usability or operational effort and it is not settled in <decisions> (or is marked ASK), stop and ask me first. Ask at most four short multiple-choice questions at a time, put the recommended option first, and say in one line what each option means in daily operation. Then continue.
</rules for trade-offs>

<research>
Before writing, verify current facts with web search, and cite the pages you used in a "Sources" section at the end. In particular verify:
- Ubuntu 26.04 changes that affect hardening: sudo-rs and rust-coreutils as defaults, OpenSSH and chrony versions, AppArmor version and the restriction of unprivileged user namespaces (kernel.apparmor_restrict_unprivileged_userns, kernel.apparmor_restrict_unprivileged_unconfined).
- Which scap-security-guide release contains content for Ubuntu 26.04 (data stream ssg-ubuntu2604-ds.xml) and which profiles it offers; what to do if no CIS profile for 26.04 exists yet.
- Autoinstall (cloud-init) storage configuration for custom LVM layouts with separate /home, /tmp, /var, /var/tmp, /var/log, /var/log/audit and a container storage volume.
- sudo-rs limitations with SSSD sudo rules and how to switch to sudo.ws.
- Rootless Podman on Ubuntu 26.04: AppArmor userns profile, subuid/subgid, lingering, pasta networking, Quadlet units, unprivileged ports.
- Docker rootful hardening (daemon.json options, docker group, DOCKER-USER chain, Docker bypassing ufw) and Docker rootless on Ubuntu (AppArmor profile for rootlesskit, port limits).
- GitLab container requirements (shm size, SSH port, volumes, running as root inside the container) and Artifactory container requirements (UID 1030, ports 8081/8082, PostgreSQL, node id/ip for Podman).
- certmonger (ipa-getcert) with a post-save command to reload services in containers.
Do not present anything you could not verify as fact. Mark it as "to verify during the first build" in the open-items list.
</research>

<structure>
Write one document with these sections, in this order:
0. Lead paragraph and a table "Decisions taken": topic | decision | day-to-day consequence. Then the example values.
1. Planning: roles and IPs, a ports table (port | protocol | from | purpose), the disk layout, and a comparison table of the three container runtimes (isolation, compatibility, effort, CIS conflicts, recommendation).
2. Proxmox VM: complete `qm create` example (UEFI, Secure Boot, virtio, second disk for container data, firewall), placement and backup notes.
3. Installation: autoinstall file with the CIS partition layout and the container volume, internal mirror, minimal server, no snaps; ISO and checksum handling.
4. Base hardening: internal APT sources (deb822), removing snapd and unneeded packages, SSH (listen on admin IP only, keys/Kerberos only), firewall (one firewall framework: nftables; how each runtime interacts with it), sysctl table, kernel module blacklist, AppArmor (enforce, userns restrictions), PAM password and lockout policy, auditd rules, AIDE (excluding container storage), journald and remote rsyslog, chrony, unattended-upgrades from the internal mirror or not, core dumps, login banners.
5. OpenSCAP: obtain and verify the content for 26.04, baseline scan, remediation before services, tailoring file for the deviations the services require, scan-only afterwards.
6. FreeIPA client: enrollment with one-time password, HBAC, the sudo-rs/SSSD decision with both variants, sudo via passkey ticket (pam_sss_gss), service principals and certificates via ipa-getcert with post-save commands.
7. Container runtime – three variants, each complete: 7A Podman rootless, 7B Docker rootful, 7C Docker rootless. For each: packages, service user or daemon configuration, storage on the container volume, AppArmor, networking and how ports 22/443 on the service IPs reach the containers, systemd integration, logging to journald.
8. Common container hardening: image transfer and digest pinning, no :latest, non-root where the image allows it, capabilities, no-new-privileges, read-only root filesystems where possible, resource limits, secrets handling, update procedure for images.
9. GitLab container: complete unit/compose for each runtime variant, gitlab.rb settings (external URL, TLS from certmonger, SSH on port 22 of the service IP, LDAP to FreeIPA, sign-up off, usage ping off, Prometheus/exporters bound locally), backups (application backup plus config and secrets).
10. Artifactory container with PostgreSQL: complete units/compose, system.yaml, TLS termination, LDAP to FreeIPA, backups (pg_dump plus filestore).
11. Monitoring, logging, backup: Checkmk agent and container plugins, what to alert on, application-consistent backups before the PBS job.
12. Acceptance: test-matrix table test | expected result (CIS scan shows only documented deviations, SSH only from admin VLAN, no service reachable except 22/443 on the service IPs, containers do not run as host root in rootless variants, AppArmor confinement, sudo works only with passkey ticket, certificate renewal reloads the services, backup restore of GitLab and Artifactory, reboot brings all services back).
13. Operations: OS updates via snapshot channels, image updates, certificate renewal, rescans, access reviews, emergencies.
14. Deliberate deviations and open items: table CIS control | reason | compensation (e.g. IP forwarding for containers, user namespaces, container storage mount options, docker group), then a checklist of everything to verify during the first build.
15. Sources: the pages you actually opened.
</structure>

<style>
- Language: English. Plain, short sentences (under 25 words), paragraphs of at most three sentences.
- Each section starts with one sentence stating its point. No introductions, no recaps, no "key takeaways".
- Numbered lists for ordered steps, tables for comparisons and checklists, code blocks for every command and config file. Commands must be complete and copy-pasteable, using the example values above; placeholders in <angle brackets>.
- Say plainly where something is a limitation or a risk, and how it is mitigated.
- Never put secrets on the command line where they land in shell history; always explain where secrets are kept.
</style>

<output>
One Markdown document. Title: "Hardening Ubuntu Server 26.04 for containerized services". After the title, an "As of" date line.
</output>
```
