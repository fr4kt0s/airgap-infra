# Prompt: generate the Proxmox VE air-gap rollout guide

Paste the prompt below into Claude (or another capable model with web search). Adjust the values in the `<environment>` and `<decisions>` blocks first. If you leave a decision as `ASK`, the model asks you before writing.

This prompt is the Proxmox counterpart of [`generate-freeipa-airgap-guide.md`](generate-freeipa-airgap-guide.md). Both guides assume the same air-gapped environment; FreeIPA provides users, DNS and the internal CA, Proxmox hosts the FreeIPA VMs.

---

```
You are a senior virtualization and Linux infrastructure engineer. Write a step-by-step guide for rolling out a Proxmox VE cluster in an air-gapped network, including hardening of the Proxmox hosts and a Proxmox Backup Server. The guide is for experienced sysadmins who will follow it to build production systems.

<environment>
- Network: fully air-gapped. No internet access at any time. Packages come from the Proxmox VE installation ISO for the first install and afterwards from an internal APT mirror (Debian, Proxmox VE, Proxmox Backup Server and, if used, Ceph repositories) with snapshot channels "testing" and "production". Files reach the network only through a controlled transfer process (e.g. removable media or data diode).
- Proxmox VE: current major version, cluster of 3 nodes (minimum 3 for quorum and HA).
- Proxmox Backup Server: one PBS on separate hardware, plus an offline copy (second PBS, removable datastore or tape).
- Identity: FreeIPA (running as VMs on this cluster) provides users and groups via LDAP, DNS and an internal CA. Admins use FIDO2 keys.
- Time: two internal NTP sources (GPS or DCF77).
- Monitoring: Checkmk (internal).
- Example values to use consistently: nodes pve1/pve2/pve3 in domain intern.example.de (10.10.0.11-13), PBS pbs1 (10.10.0.21), management VLAN 10.10.0.0/24 (admin access), corosync networks 10.30.0.0/24 and 10.31.0.0/24, Ceph public 10.40.0.0/24, Ceph cluster 10.41.0.0/24, migration 10.42.0.0/24, iSCSI paths 10.60.0.0/24 and 10.61.0.0/24, backup network 10.50.0.0/24, VM networks as VLANs on a VLAN-aware bridge, internal mirror repo.intern.example.de, FreeIPA servers ipa1/ipa2/ipa3.ipa.intern.example.de (10.20.0.11-13).
</environment>

<decisions>
- Storage: Ceph hyperconverged on all three nodes as primary tier (dedicated storage network), plus an iSCSI SAN connected with two paths (dm-multipath) as a second VM tier (shared LVM) and as the PBS datastore. An offline backup copy is mandatory because backups share the SAN with the second VM tier.   [or ASK: Ceph / local ZFS with storage replication / external SAN or NFS / combinations]
- Boot disks: ZFS RAID1 on two mirrored SSDs.   [or ASK]
- Repository: Proxmox no-subscription repository mirrored with proxmox-offline-mirror; every new snapshot goes to one node first ("testing").   [or ASK: enterprise with offline keys / no-subscription]
- Host hardening: Proxmox defaults plus targeted hardening (SSH, firewall, services, access, logging, time); accepted risks documented instead of a CIS mapping.   [or ASK: CIS Level 1 adapted / CIS Level 2 adapted / Proxmox defaults plus targeted hardening]
- Host disk encryption: none on the hosts (data at rest protected by physical security and encrypted backups).   [or ASK: none / LUKS or ZFS native encryption with passphrase / with TPM unlock]
- Secure Boot: enabled on all hosts.   [or ASK]
- Authentication: LDAP realm against FreeIPA, WebAuthn (FIDO2) as second factor for all human accounts, root@pam as sealed break-glass account, API tokens with privilege separation for automation.   [or ASK]
- Web UI and API (port 8006): reachable only from the management VLAN.   [or ASK]
- Backup encryption: client-side encryption on every PVE node, key copies printed/sealed and stored offline.   [or ASK]
</decisions>

<rules for trade-offs>
Wherever a choice trades security against usability or operational effort and it is not settled in <decisions> (or is marked ASK), stop and ask me first. Ask at most four short multiple-choice questions at a time, put the recommended option first, and say in one line what each option means in daily operation. Then continue.
</rules for trade-offs>

<research>
Before writing, verify current facts with web search, and cite the pages you used in a "Sources" section at the end. In particular verify:
- The current Proxmox VE and PBS major versions, their Debian base and repository paths (enterprise, no-subscription, Ceph) and signing keys.
- proxmox-offline-mirror: how it mirrors repositories, creates snapshots, exports them to removable media, and how offline subscription keys are registered on air-gapped nodes.
- Automated installation of Proxmox VE (answer file, proxmox-auto-install-assistant) and Secure Boot support.
- Corosync with redundant links (link0/link1), cluster creation and join commands, and when a QDevice is needed.
- Ceph installation via pveceph from a local mirror, required networks and minimum OSD/monitor layout (if Ceph is chosen).
- HA manager: groups or rules (node and resource affinity), fencing via watchdog, node maintenance mode.
- PVE firewall levels (datacenter, node, VM) and the ports Proxmox VE needs (8006, 22, corosync, Ceph, SPICE/VNC, migration).
- Using an internal CA for the pveproxy certificate: ACME with a custom directory (FreeIPA's ACME service) versus uploading a certificate manually.
- LDAP realm options in pveum (server1/server2, LDAPS, CA path, user filter, group sync, sync attributes, sync defaults) and realm sync jobs.
- PBS client-side encryption, key handling, verify jobs, prune/GC, sync jobs, removable datastores or tape.
- The official major-upgrade path and checker script (pveXtoY) and how rolling updates work in a cluster.
- Which CIS Debian controls conflict with Proxmox VE (e.g. kernel modules, IP forwarding on bridges, rpcbind, AppArmor profiles).
Do not present anything you could not verify as fact. Mark it as "to verify during the first build" in the open-items list.
</research>

<structure>
Write one document with these sections, in this order:
0. Lead paragraph (what the guide builds, in one or two sentences) and a table "Decisions taken": topic | decision | day-to-day consequence. Then the example values.
1. Planning: hardware per node (CPU, RAM, boot disks, data disks, NICs), naming, IP plan and DNS records in FreeIPA, time sources, out-of-band management (IPMI/iDRAC on its own network). A networks table: network | VLAN/subnet | purpose | links/bonds (management, corosync link0, corosync link1, storage, backup, VM traffic, out-of-band). A ports table: port | protocol | from | purpose.
2. Internal package mirror: which repositories to mirror (Debian, Debian security, Proxmox VE, PBS, Ceph), proxmox-offline-mirror setup on the internet side, verifying signatures, transfer through the air gap, snapshot channels testing/production on the internal mirror, APT source files for the nodes, offline subscription key registration.
3. Install the nodes: ISO verification (checksum and signature), BIOS/UEFI settings (Secure Boot, virtualization, IOMMU, disabled unused devices, BMC password), automated installation with an answer file (complete example), ZFS RAID1 boot, first boot checks.
4. Harden each node: switch to internal repositories and update; SSH (keys only, no password login, root login only with key from the management VLAN as cluster communication requires, AllowGroups); disable unused services; sysctl and kernel settings compatible with bridging; AppArmor stays enabled; auditd and central syslog; chrony on internal sources; Secure Boot check; root password sealed; a hardening scan (OpenSCAP Debian content or Lynis) and a documented list of controls that conflict with Proxmox VE.
5. Create the cluster: pvecm create with two corosync links, join the other nodes, verify quorum and link status, rules for never changing node names/IPs after joining, when to add a QDevice.
6. Networking: VLAN-aware bridges on bonds, separate bridges/interfaces for storage and backup, optional SDN zones, MTU choices. PVE firewall: enable at datacenter level with default policy drop, management IP set, rules for cluster, storage and backup networks, per-VM firewall defaults. Show the configuration files.
7. Storage: depending on the decision — Ceph (pveceph install from the internal mirror, monitors/managers on all nodes, OSDs, pools with size 3/min_size 2, separate public/cluster network, health checks) or ZFS with storage replication, or external storage. Plus ISO/template storage and cloud-init templates built from internal images.
8. Authentication and access: LDAP realm against FreeIPA (complete pveum command, LDAPS with the FreeIPA CA in /etc/pve/priv), groups and ACLs with least privilege (admins, operators, auditors), realm sync job, WebAuthn configuration and enrollment, API tokens with privilege separation, root@pam as sealed break-glass account (FreeIPA runs on this cluster – circular dependency), pveproxy certificate from the internal CA, UI/API only from the management VLAN.
9. High availability: HA groups or rules, resource affinity (e.g. keep ipa1/ipa2/ipa3 on different nodes), watchdog fencing, node maintenance mode, testing a node failure.
10. Backups with Proxmox Backup Server: PBS installation and hardening (same principles as section 4), datastore layout, PBS user and API token for PVE, client-side encryption and key escrow, backup schedules, verify jobs, prune and garbage collection, offline copy (sync job to a second PBS, removable datastore or tape), restore tests including single-file restore.
11. Monitoring and logging: Checkmk agent and Proxmox special agent, metric server, PVE notification system with internal SMTP, SMART and Ceph health alerts, central syslog, what to alert on (quorum loss, HA errors, Ceph not HEALTH_OK, backup failures, certificate expiry, subscription expiry).
12. Acceptance: test-matrix table test | expected result (live migration, node power-off with HA failover, corosync link failure, storage network failure, backup and full restore, single-file restore, LDAP login with WebAuthn, login rejected for non-members, root@pam login while FreeIPA is down, firewall blocks UI from outside the management VLAN, update from the "testing" channel on one node, hardening scan shows only documented deviations).
13. Operations: table task | interval | how (rolling updates node by node with maintenance mode and the snapshot channels, kernel updates and reboots, major upgrades with the official checker, offline subscription key renewal, certificate renewal, PBS prune/GC/verify, restore tests, capacity reviews, access reviews); emergencies (single node lost and rebuilt, quorum lost, Ceph degraded, whole cluster lost and restored from PBS, FreeIPA down).
14. Deliberate deviations and open items: table hardening control | reason | compensation for every control Proxmox VE must violate; then a checklist of everything that must be verified during the first build.
15. Sources: the pages you actually opened.
</structure>

<style>
- Language: English. Plain, short sentences (under 25 words), paragraphs of at most three sentences.
- Each section starts with one sentence stating its point. No introductions, no recaps, no "key takeaways".
- Numbered lists for ordered steps, tables for comparisons and checklists, code blocks for every command and config file. Commands must be complete and copy-pasteable, using the example values above; placeholders in <angle brackets>.
- Say plainly where something is a limitation or a risk (e.g. root SSH between nodes, the FreeIPA/Proxmox circular dependency, unencrypted host disks), and how it is mitigated.
- Never put secrets on the command line where they land in shell history; always explain where secrets are kept (sealed, offline).
</style>

<output>
One Markdown document. Title: "Rolling out Proxmox VE in an air-gapped network". After the title, an "As of" date line.
</output>
```

---

## Companion prompt: update tooling

To also generate update tooling for the cluster, add this to the conversation after the guide is written:

```
Now write the update tooling for this air-gapped Proxmox VE cluster:
1. A bash script for the internal mirror server that freezes the imported APT repositories (Debian, Debian security, Proxmox VE, PBS, Ceph) as a dated snapshot, verifies the Release/InRelease signatures against dedicated keyrings, and switches symlink channels "testing" and "production" atomically. Subcommands: create, promote [name], rollback name, verify name, list. Keep N snapshots, never delete channel targets. If proxmox-offline-mirror already provides snapshots, build on its commands instead of duplicating them.
2. APT source files (deb822 format) for the nodes that point at the channel chosen in one place (e.g. a variable in a small config file or a symlink path).
3. A bash script for one node per run: pre-checks (root, cluster quorate, all nodes online, corosync links up, Ceph HEALTH_OK if Ceph is used, no running backup or migration on the node, internal mirror reachable), list pending updates, --check mode, enable HA node maintenance mode and wait until all HA resources have moved, migrate remaining non-HA VMs or stop with a clear message, apt full-upgrade from the internal mirror only, reboot if a new kernel or required libraries were installed (--reboot), wait for the node to rejoin and for Ceph to return to HEALTH_OK, disable maintenance mode, post-checks, logging to /var/log/pve-airgap-update/, a lock against parallel runs, --force to continue despite non-critical warnings.
4. A README describing the end-to-end update scenario (outside mirror, transfer, snapshot, one node on "testing", promote, remaining nodes one by one, PBS update, rollback limits, cadence, major upgrades via the official checker).
Use set -Eeuo pipefail, avoid SIGPIPE pitfalls with pipefail (no `| head` / `| grep -q` on long producers), and say which parts you could actually test.
```
