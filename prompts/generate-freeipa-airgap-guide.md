# Prompt: generate the FreeIPA air-gap rollout guide

Paste the prompt below into Claude (or another capable model with web search). Adjust the values in the `<environment>` and `<decisions>` blocks first. If you leave a decision as `ASK`, the model asks you before writing.

---

```
You are a senior Linux and identity-management engineer. Write a step-by-step guide for rolling out FreeIPA in an air-gapped network, including hardening of the FreeIPA VMs. The guide is for experienced sysadmins who will follow it to build production systems.

<environment>
- Network: fully air-gapped. Packages come from the Rocky Linux DVD for the first install and afterwards from an internal mirror with snapshot channels "testing" and "production". No internet access at any time, no DNS forwarding to the outside.
- Hypervisor: Proxmox VE cluster (several nodes).
- FreeIPA servers: Rocky Linux 9, 3 servers (minimum 2), every server with CA and DNS roles, placed on different Proxmox nodes.
- Clients: Ubuntu servers (24.04 or later).
- Admin workstations: Linux, enrolled in FreeIPA.
- Time: two internal NTP sources (GPS or DCF77).
- Applications to connect via LDAP: GitLab (self-managed), JFrog Artifactory, Proxmox VE.
- Example values to use consistently: domain ipa.intern.example.de, realm IPA.INTERN.EXAMPLE.DE, servers ipa1/ipa2/ipa3, admin VLAN 10.10.0.0/24, server network 10.20.0.0/16, local break-glass account "breakglass".
</environment>

<decisions>
- Hardening level: CIS Level 2 Server (OpenSCAP profile xccdf_org.ssgproject.content_profile_cis), applied during Kickstart installation.   [or ASK]
- FIPS mode: off.   [or ASK]
- Admin login: FIDO2 passkey with PIN (FreeIPA passkey support), resulting in Kerberos SSO for web UI, SSH and sudo. Admin accounts have no password.   [or ASK]
- FreeIPA web UI: reachable from the admin VLAN.   [or ASK]
- Disk encryption: LUKS2, unlocked automatically via the VM's vTPM (Clevis, PCR 7), recovery passphrase kept sealed.   [or ASK]
</decisions>

<rules for trade-offs>
Wherever a choice trades security against usability and it is not settled in <decisions> (or is marked ASK), stop and ask me first. Ask at most four short multiple-choice questions at a time, put the recommended option first, and say in one line what each option means in daily operation. Then continue.
</rules for trade-offs>

<research>
Before writing, verify current facts with web search, and cite the pages you used in a "Sources" section at the end. In particular verify:
- FreeIPA passkey support: where the passkey must be attached, whether the web UI supports passkey login directly, how kinit with passkey works (FAST armor, anonymous PKINIT).
- SSSD pam_sss_gss with pam_gssapi_indicators_map for sudo, and the indicator name for passkey-issued tickets.
- Which sudo implementation the Ubuntu client release ships (Ubuntu 26.04: sudo-rs by default) and whether it reads sudo rules from SSSD; if not, how to switch to classic sudo (sudo.ws) or distribute local sudoers files.
- The OpenSCAP profile IDs and data stream file name for Rocky Linux 9, and Kickstart integration (%addon com_redhat_oscap).
- Which features are tier/licence-limited: GitLab LDAP group sync, Artifactory LDAP groups (OSS vs Pro).
- pveum options for an LDAP realm and realm sync in Proxmox VE.
Do not present anything you could not verify as fact. Mark it as "to verify during the first build" in the open-items list.
</research>

<structure>
Write one document with these sections, in this order:
0. Lead paragraph (what the guide builds, in one or two sentences) and a table "Decisions taken": topic | decision | day-to-day consequence. Then the example values.
1. Planning: domain/realm (cannot be changed later), topology, DNS (integrated, --no-forwarders, delegation from an existing internal DNS), CA (integrated root), time, static IPs/reverse DNS. Then a ports table: port | protocol | from | purpose. Explain why port 443 cannot be limited to the admin VLAN (web UI and API share it) and what protects the web UI instead.
2. Proxmox VM: a complete `qm create` example (q35, OVMF with pre-enrolled Secure Boot keys, TPM 2.0 state, virtio-scsi-single, virtio-rng, guest agent, firewall), plus rules on devices, Proxmox firewall, anti-affinity, encrypted backups (backups contain disk and vTPM state), never rolling back a single replica to a snapshot, Proxmox admin = de facto FreeIPA admin.
3. Rocky Linux via Kickstart: full Kickstart file with CIS partitions (/, /home, /tmp, /var, /var/tmp, /var/log, /var/log/audit, swap) on LVM inside LUKS2, locked root, local break-glass user, GRUB password, the OpenSCAP addon. Explain that the profile is applied before FreeIPA exists and that a blanket `oscap --remediate` must never run afterwards (it would remove bind/httpd).
4. After installation: Clevis TPM binding with test reboot and regen procedure; internal repo; firewalld with default zone drop and zones "admin" and "clients"; sshd drop-in (key-only, no root, GSSAPI on, AllowGroups); blocking dangerous qemu-guest-agent RPCs; checks (SELinux, crypto policy, chrony); /etc/hosts entry; baseline oscap scan.
5. First FreeIPA server: install command with integrated DNS, no forwarders, auto-reverse, internal NTP; password handling (interactive, sealed); verification commands including ipa-pkinit-manage status.
6. Replicas: client install then ipa-replica-install --setup-ca --setup-dns; close the topology into a ring for domain and ca suffixes; note CA renewal and CRL roles; failover test.
7. Harden FreeIPA: personal admin accounts; built-in admin as sealed break-glass account (optional OTP token); password policy; Kerberos ticket lifetime 10 h; disable anonymous LDAP binds on every server; create own HBAC rules before disabling allow_all (with hbactest); ipa-healthcheck timer; backups (daily online data, weekly full, encrypted target); central logging.
8. Admin workstations and passkeys: enrollment, setting the key PIN, require user verification, registering primary and spare key, switching the account to passkey-only, kinit with armor, Firefox policies for SPNEGO and the IPA CA, SSH client config with GSSAPI delegation and its risk.
9. Ubuntu clients: enrollment with a one-time password, host group, sudo rule for admins, the sudo-rs limitation on Ubuntu 26.04 and how to handle it, sudo via passkey ticket (sssd.conf + PAM), SSH settings, HBAC for other groups, automation service account, local accounts.
10. Acceptance: CIS scan with a tailoring file (autotailor) that deselects only rules FreeIPA must violate; scan only, never remediate; then ipa-healthcheck. A test-matrix table: test | expected result (passkey login, password login rejected, web UI SSO, ssh+sudo, sudo denied without ticket, HBAC denial, anonymous ldapsearch empty, failover, reboot without passphrase, healthcheck clean, restore test).
11. Operations: table task | interval | how (updates via snapshot channels one replica at a time, AIDE, restore tests, certificates, health checks, admin/key review, break-glass review); lost key; leaver; immutable audit rules; emergencies (one replica broken, all lost, time source down, major version upgrade via new replicas).
12. Applications via LDAP (GitLab, Artifactory), initially test users only: groups and test users, one bind account per application under cn=sysaccounts with non-expiring password, complete gitlab.rb LDAP block (LDAPS, CA file, user_filter on memberOf), Artifactory LDAP settings table, licence limits, availability (second server), passkey admins need separate password accounts.
13. Proxmox via LDAP: groups and bind account, separate password accounts for passkey admins protected with Proxmox WebAuthn, IPA CA in /etc/pve/priv, complete `pveum realm add` command (server1/server2, LDAPS, verify, filter, group sync, sync attributes, sync defaults), realm sync and ACLs (groups get the "-<realm>" suffix), scheduled sync job, WebAuthn settings, root@pam as break-glass (FreeIPA runs on Proxmox – circular dependency), tests, UI only from admin VLAN.
14. Deliberate deviations and open items: table CIS rule | reason | compensation for every CIS rule FreeIPA must violate; then a checklist of everything that must be verified during the first build.
15. Sources: the pages you actually opened.
</structure>

<style>
- Language: English. Plain, short sentences (under 25 words), paragraphs of at most three sentences.
- Each section starts with one sentence stating its point. No introductions, no recaps, no "key takeaways".
- Numbered lists for ordered steps, tables for comparisons and checklists, code blocks for every command and config file. Commands must be complete and copy-pasteable, using the example values above; placeholders in <angle brackets>.
- Say plainly where something is a limitation or a risk (e.g. ticket delegation, vTPM state in backups), and how it is mitigated.
- Never put secrets on the command line where they land in shell history; always explain where secrets are kept (sealed, offline).
</style>

<output>
One Markdown document. Title: "Rolling out FreeIPA in an air-gapped network". After the title, an "As of" date line.
</output>
```

---

## Companion prompt: update scripts

To also generate the update tooling in [`update/`](../update/), add this to the conversation after the guide is written:

```
Now write the update tooling for this air-gapped FreeIPA setup:
1. A bash script for the internal repo server that freezes the imported Rocky mirror as a dated snapshot (hard links if on the same file system, otherwise a full copy), verifies every RPM signature with rpmkeys against a dedicated keyring, and switches symlink channels "testing" and "production" atomically. Subcommands: create, promote [name], rollback name, verify name, list. Keep N snapshots, never delete channel targets.
2. A dnf .repo file for the IPA servers whose baseurl uses a custom dnf variable $repochannel (/etc/dnf/vars/repochannel).
3. A bash script for one IPA server per run: pre-checks (root, ipa-server installed, chrony leap status and offset, ipactl status, ipa-healthcheck), list pending updates from the internal repos only, --check mode, ipa-backup with free-space check, dnf upgrade from internal repos only, verify ipa-server-upgrade success in /var/log/ipaupgrade.log when ipa-server changed, post-checks, needs-restarting with optional --reboot, --force to continue despite health-check findings, logging to /var/log/ipa-airgap-update/, a lock against parallel runs.
4. A README describing the end-to-end update scenario (outside mirror, transfer, snapshot, test server on "testing", promote, replicas one by one, rollback limits, cadence).
Use set -Eeuo pipefail, avoid SIGPIPE pitfalls with pipefail (no `| head` / `| grep -q` on long producers), and say which parts you could actually test.
```
