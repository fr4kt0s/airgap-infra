# Rolling out FreeIPA in an air-gapped network

As of: 2026-11-28 · German original: [`freeipa-einfuehrung-airgap.md`](freeipa-einfuehrung-airgap.md)

This guide rolls out FreeIPA in thirteen steps: two to three hardened Rocky Linux 9 VMs on Proxmox, admin login with FIDO2 passkeys and Kerberos single sign-on, Ubuntu servers as clients. All packages come from the Rocky DVD and afterwards from the internal repository.

## Decisions taken

| Topic | Decision | Day-to-day consequence |
| --- | --- | --- |
| Hardening | CIS Level 2 Server (OpenSCAP profile `cis`) | Separate partitions, immutable audit rules (changes need a reboot), 15 min session timeout |
| FIPS mode | No | Modern crypto via the system-wide `DEFAULT` policy, no FIPS compatibility issues |
| Admin login | Passkey (FIDO2 key with PIN) | Works only on enrolled Linux workstations with the key plugged in |
| Admin machines | Linux workstations, enrolled in FreeIPA | Passkey login yields a Kerberos ticket for web UI, SSH and sudo |
| Web UI | Reachable from the admin VLAN | Port 443 must still be open for clients (see step 1) |
| Disks | LUKS, unlocked automatically via the VM's vTPM | Protects copied disk images, not against Proxmox admins |

Example values used in this guide: domain `ipa.intern.example.de`, realm `IPA.INTERN.EXAMPLE.DE`, servers `ipa1`, `ipa2`, `ipa3`, admin VLAN `10.10.0.0/24`, server network `10.20.0.0/16`. Replace them with yours.

## Step 1: Planning

Domain and realm cannot be changed after installation. Decide and document them first.

1. **Domain and realm:** a subdomain of a domain you own (e.g. `ipa.intern.example.de`). No `.local`, no made-up top-level domain. The realm is the same domain in upper case.
2. **Topology:** three servers, at least two. Each one gets the CA and DNS roles, so nothing is missing when one server fails. The VMs run on different Proxmox nodes.
3. **DNS:** FreeIPA's integrated DNS without forwarding to the internet (`--no-forwarders`). If an internal DNS server already exists, it delegates the zone `ipa.intern.example.de` to the IPA servers.
4. **CA:** integrated CA with its own root (default). The root certificate goes to all clients and workstations; `ipa-client-install` does this for enrolled machines.
5. **Time:** two internal NTP sources (GPS or DCF77). Kerberos fails at a skew of about 5 minutes.
6. **Static IPs** and reverse DNS for every IPA server.

## Networks and ports

| Port | Protocol | From | Purpose |
| --- | --- | --- | --- |
| 22 | TCP | admin VLAN only | SSH to the IPA servers |
| 53 | TCP/UDP | clients, admin VLAN | DNS |
| 80, 443 | TCP | clients, admin VLAN, replicas | API, enrollment, certificate status (OCSP/CRL), web UI |
| 88, 464 | TCP/UDP | clients, admin VLAN, replicas | Kerberos, password changes |
| 389, 636 | TCP | clients, admin VLAN, replicas | LDAP/LDAPS, replication |

Port 443 carries both the web UI and the API. Clients need the API for enrollment and certificates, so the web UI cannot be limited to the admin VLAN by firewall. The effective protection is: admin accounts sign in with passkeys only (step 8), and clients get no admin rights. All other networks cannot reach the IPA servers at all.

## Step 2: Create the Proxmox VM

Each IPA VM gets UEFI with Secure Boot, a virtual TPM 2.0 and only the devices it needs. Example for `ipa1` (adjust IDs, storage and VLAN):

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

- **Resources:** 2 vCPUs, 8 GB RAM (4 GB minimum), 80 GB disk. The DVD ISO contains BaseOS and AppStream with all FreeIPA packages.
- **No unnecessary devices:** no USB passthrough, no audio, no SPICE clipboard. Console via noVNC only.
- **Enable the Proxmox firewall** for the VM with the same rules as in step 1, plus MAC and IP filters against spoofing.
- **Placement:** `ipa1` to `ipa3` on different nodes, enforced by an HA rule (anti-affinity) or fixed node assignment.
- **Backups:** Proxmox backups contain the disk and the vTPM state, so LUKS does not protect them. Use client-side encryption of the Proxmox Backup Server and keep the key offline.
- **Snapshots:** never roll a single replica back to an old snapshot. This breaks replication. A broken replica is rebuilt (step 6).
- **Proxmox access:** whoever administers Proxmox effectively controls FreeIPA. Keep Proxmox roles tight and use 2FA for Proxmox logins.

## Step 3: Install Rocky Linux via Kickstart

The Kickstart installation creates the CIS partitions and LUKS and applies the CIS Level 2 profile during installation. Every IPA VM is built the same way and can be recreated at any time. The file lives on the internal repo server; boot with the parameter `inst.ks=http://repo.intern.example.de/ks/ipa1.ks`.

```
text
lang en_US.UTF-8
keyboard de
timezone Europe/Berlin --utc
timesource --ntp-server=ntp1.intern.example.de
timesource --ntp-server=ntp2.intern.example.de
network --bootproto=static --ip=10.20.0.11 --netmask=255.255.0.0 --gateway=10.20.0.1 --nameserver=10.20.0.53 --hostname=ipa1.ipa.intern.example.de --activate

rootpw --lock
user --name=notfall --groups=wheel --iscrypted --password=<hash from: openssl passwd -6>
bootloader --iscrypted --password=<hash from: grub2-mkpasswd-pbkdf2>

zerombr
clearpart --all --initlabel
part /boot/efi --fstype=efi --size=600
part /boot --fstype=xfs --size=1024
part pv.01 --size=1 --grow --encrypted --luks-version=luks2 --passphrase=<recovery passphrase>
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

- **Profile:** `xccdf_org.ssgproject.content_profile_cis` is the "CIS Level 2 – Server" profile in the `scap-security-guide` package. Among other things it sets mount options (`nodev`, `nosuid`, `noexec` for `/tmp`, `/var/tmp`, `/dev/shm`), auditd, AIDE, SSH and password rules.
- **Order matters:** the profile is applied now, while FreeIPA is not yet installed. Never run a blanket `oscap … --remediate` again later: rules such as "remove DNS server" or "remove web server" would destroy FreeIPA. From then on only scan, with tailoring (step 10).
- **Account `notfall`** (German for "emergency"): local console account until FreeIPA runs, and break-glass access afterwards. Keep the password sealed.
- **Recovery passphrase:** stays as a second LUKS key after TPM binding. Keep it sealed; do not leave it in the Kickstart file on the server (delete the file after installation, or use a placeholder and enter the passphrase at the console).

## Step 4: After installation

Before FreeIPA, finish the base hardening and scan it as a baseline. Run all commands as `notfall` with `sudo` at the console.

1. **Bind LUKS to the vTPM** (PCR 7 = Secure Boot state), then test a reboot without passphrase:

    ```
    lsblk -f                      # find the LUKS partition, e.g. /dev/sda3
    clevis luks bind -d /dev/sda3 tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
    dracut -f && reboot
    ```

    If firmware or Secure Boot keys change, the VM asks for the passphrase again. Then run `clevis luks regen -d /dev/sda3 -s 1`.
2. **Internal repository:** add `intern-rocky.repo` from [`update/`](../update/) (channel `production`), disable the original repos, run `dnf upgrade`.
3. **Firewall:** default zone `drop`, openings only for known networks:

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
4. **SSH** in `/etc/ssh/sshd_config.d/00-local.conf` (on Rocky the first value found wins, hence `00-`):

    ```
    PermitRootLogin no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    GSSAPIAuthentication yes
    AllowGroups wheel admins
    ```

    Until FreeIPA runs, `notfall` logs in with an SSH key from the admin VLAN. The Kerberos login from step 8 needs `GSSAPIAuthentication yes`; if the CIS profile disables it, that is a documented deviation (see "Deliberate deviations").
5. **QEMU guest agent:** `/etc/sysconfig/qemu-ga` must list `guest-exec*`, `guest-file-*` and `guest-set-user-password` in `BLOCK_RPCS`. Otherwise the Proxmox host can run commands inside the VM.
6. **Check:** `getenforce` returns `Enforcing`, `update-crypto-policies --show` shows `DEFAULT` (possibly with CIS subpolicies), `chronyc sources` shows both internal time sources.
7. **Make the own name resolvable:** `10.20.0.11 ipa1.ipa.intern.example.de ipa1` in `/etc/hosts` (the installer requires it).
8. **Save the baseline scan:**

    ```
    oscap xccdf eval --profile xccdf_org.ssgproject.content_profile_cis \
      --report /root/cis-before-ipa.html /usr/share/xml/scap/ssg/content/ssg-rl9-ds.xml
    ```

## Step 5: Install the first FreeIPA server

The first server gets CA, DNS and KDC; installation takes about 15 to 20 minutes.

```
dnf install ipa-server ipa-server-dns ipa-healthcheck

ipa-server-install \
  --domain=ipa.intern.example.de --realm=IPA.INTERN.EXAMPLE.DE \
  --hostname=ipa1.ipa.intern.example.de --ip-address=10.20.0.11 \
  --setup-dns --no-forwarders --auto-reverse \
  --ntp-server=ntp1.intern.example.de --ntp-server=ntp2.intern.example.de
```

- **Passwords** for `admin` and the Directory Manager are prompted by the installer. Do not pass them with `-a`/`-p`, or they end up in the shell history. Both at least 20 characters, kept sealed (e.g. two envelopes in a safe, four-eyes principle).
- **On errors:** check `/var/log/ipaserver-install.log` and `/var/log/pki/`. Common causes in an air gap: name not resolvable, time not in sync.

Check:

```
kinit admin
ipa ping
ipactl status
ipa-healthcheck --failures-only
dig +short SRV _kerberos._udp.ipa.intern.example.de @127.0.0.1
ipa-pkinit-manage status        # must show "enabled"; passkeys need anonymous PKINIT
```

## Step 6: Set up replicas

`ipa2` and `ipa3` are built like `ipa1` following steps 2 to 4 (own IP, `ipa1` as name server in the Kickstart file) and then become full replicas with CA and DNS.

```
# on ipa2: enroll first, then promote to replica
dnf install ipa-server ipa-server-dns ipa-healthcheck
ipa-client-install --domain=ipa.intern.example.de --server=ipa1.ipa.intern.example.de --principal=admin
kinit admin
ipa-replica-install --setup-ca --setup-dns --no-forwarders
```

After `ipa3`, close the replication paths into a ring, for both directory and CA:

```
ipa topologysegment-add domain ipa2-ipa3 --leftnode=ipa2.ipa.intern.example.de --rightnode=ipa3.ipa.intern.example.de
ipa topologysegment-add ca     ipa2-ipa3 --leftnode=ipa2.ipa.intern.example.de --rightnode=ipa3.ipa.intern.example.de
ipa topologysuffix-verify domain
ipa topologysuffix-verify ca
```

- **Note the roles:** `ipa config-show | grep -i renewal` (CA renewal server) and `ipa-crlgen-manage status` (CRL generation). Both roles sit on one server; move them before that server is decommissioned.
- **Name servers:** afterwards each server's `/etc/resolv.conf` points to itself. Clients get all three IPA servers as name servers.
- **Failover test:** shut down `ipa1`, run `kinit admin` and `ipa user-find` from another machine, start `ipa1` again, run `ipa-healthcheck --failures-only` on all three.

## Step 7: Harden FreeIPA

After installation, create personal admin accounts, turn the built-in `admin` account into a break-glass account and close the open default rules.

1. **Personal admin accounts** instead of `admin` for daily work:

    ```
    ipa user-add mmuster --first=Max --last=Muster
    ipa group-add-member admins --users=mmuster
    ```

    The login type (passkey only) is switched in step 8 once the key is registered.
2. **Break-glass account `admin`:** long password, sealed together with the Directory Manager password. Every use is logged and justified. Optionally add an OTP hardware token in the same safe (`ipa otptoken-add --owner=admin`, then `ipa user-mod admin --user-auth-type=password --user-auth-type=otp`).
3. **Password policy** for accounts that still use passwords:

    ```
    ipa pwpolicy-mod --minlength=14 --minclasses=3 --history=24 \
      --maxfail=5 --failinterval=60 --lockouttime=600
    ```
4. **Limit Kerberos tickets** to one working day: `ipa krbtpolicy-mod --maxlife=36000 --maxrenew=604800` (10 hours, renewable up to 7 days).
5. **Disable anonymous LDAP queries**, on every server separately (this setting does not replicate):

    ```
    ldapmodify -x -D "cn=Directory Manager" -W <<'EOF'
    dn: cn=config
    changetype: modify
    replace: nsslapd-allow-anonymous-access
    nsslapd-allow-anonymous-access: rootdse
    EOF
    ```
6. **Disable the HBAC rule `allow_all`** – only after your own rules exist, otherwise you lock everyone out:

    ```
    ipa hbacrule-add admins-all-hosts --hostcat=all --servicecat=all
    ipa hbacrule-add-user admins-all-hosts --groups=admins
    ipa hbactest --user=mmuster --host=ipa2.ipa.intern.example.de --service=sshd
    ipa hbacrule-disable allow_all
    ```
7. **Regular health checks:** `systemctl enable --now ipa-healthcheck.timer` on every server. Results land in `/var/log/ipa/healthcheck/` and feed monitoring.
8. **Backups:** daily `ipa-backup --data --online` on one replica, weekly a full `ipa-backup` (stops the services briefly). Store only on an encrypted target: backups contain all Kerberos and CA keys.
9. **Collect logs centrally:** `/var/log/krb5kdc.log`, `/var/log/dirsrv/slapd-*/access`, `/var/log/httpd/`, auditd via rsyslog to the internal log server (the CIS profile requires this anyway).

## Step 8: Admin workstations and passkeys

Admins sign in at their workstation with FIDO2 key and PIN and receive a Kerberos ticket. That ticket opens the web UI, SSH to all servers and sudo without further input. Afterwards the admin accounts have no password at all.

The passkey only works on the machine where the key is plugged in. FreeIPA has no direct passkey login in the web UI; the path always goes through the workstation's Kerberos ticket.

1. **Enroll the workstation.** The best-documented path is Rocky or Fedora; Ubuntu 24.04 and later also ship the `sssd-passkey` package.

    ```
    dnf install ipa-client sssd-passkey fido2-tools
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --principal=admin
    ```
2. **Set a PIN on every key:** `fido2-token -L` lists the key, `fido2-token -C /dev/hidrawN` sets the PIN.
3. **Require the PIN globally:** `ipa passkeyconfig-mod --require-user-verification=True`
4. **Register keys**, a primary and a spare key each, at the workstation with the key plugged in:

    ```
    kinit admin
    ipa user-add-passkey mmuster --register
    ```
5. **Switch the login type**, only after a successful test with the key: `ipa user-mod mmuster --user-auth-type=passkey`. From then on, no password works for this account. `admin` stays on password.
6. **Sign in:** at the login screen or console, plug in the key, enter the PIN, touch. A new ticket within a running session:

    ```
    kinit -n @IPA.INTERN.EXAMPLE.DE -c FILE:/tmp/armor.ccache
    kinit -T FILE:/tmp/armor.ccache mmuster
    ```
7. **Web UI with the ticket:** configure Firefox via `/etc/firefox/policies/policies.json` to use Kerberos for `.ipa.intern.example.de` and to install `/etc/ipa/ca.crt` as trusted (policies `Authentication.SPNEGO` and `Certificates.Install`).
8. **SSH with the ticket**, in `~/.ssh/config` or system-wide:

    ```
    Host *.ipa.intern.example.de *.intern.example.de
        GSSAPIAuthentication yes
        GSSAPIDelegateCredentials yes
    ```

    Forwarding the ticket is needed for sudo on the target server (step 9). As with agent forwarding, root on the target server can use the ticket until it expires; the 10-hour limit from step 7 bounds this.

## Step 9: Enroll Ubuntu servers as clients

Ubuntu servers get users, SSH keys, HBAC and sudo rules from FreeIPA via SSSD. sudo for admins works through the forwarded Kerberos ticket, and only if that ticket was issued via passkey.

1. **Prerequisites:** package `freeipa-client` in the internal APT mirror, all three IPA servers as name servers, chrony pointing at the internal time sources.
2. **Enroll** with a one-time password instead of an admin login (easy to automate, e.g. with Ansible):

    ```
    # on the admin workstation
    ipa host-add srv01.intern.example.de --random     # prints a one-time password
    # on srv01
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --password='<one-time password>'
    ```
3. **Host group and sudo rule:**

    ```
    ipa hostgroup-add ubuntu-server
    ipa hostgroup-add-member ubuntu-server --hosts=srv01.intern.example.de
    ipa sudorule-add admins-root --cmdcat=all --runasusercat=all --runasgroupcat=all
    ipa sudorule-add-user admins-root --groups=admins
    ipa sudorule-add-host admins-root --hostgroups=ubuntu-server
    ```

    **Ubuntu 26.04 and later:** `sudo` is sudo-rs by default, which reads only the local sudoers files and ignores sudo rules from SSSD. On these clients the FreeIPA sudo rules above have no effect until you switch back to the classic implementation:

    ```
    ls -l /usr/bin/sudo.ws || apt install sudo      # classic sudo present?
    update-alternatives --config sudo               # choose /usr/bin/sudo.ws
    grep '^sudoers' /etc/nsswitch.conf              # must contain: sudoers: files sss
    sudo -l                                         # must list the FreeIPA rule admins-root
    ```

    Alternative: keep sudo-rs and distribute `/etc/sudoers.d/` files with configuration management; FreeIPA sudo rules are then not used on that host. Details in the [Ubuntu hardening guide](ubuntu-hardening-en.md), step 6. Ubuntu 24.04 still uses classic sudo and needs no change.
4. **sudo via passkey ticket**, in `/etc/sssd/sssd.conf` in the `[domain/ipa.intern.example.de]` section:

    ```
    pam_gssapi_services = sudo, sudo-i
    pam_gssapi_indicators_map = sudo:passkey, sudo-i:passkey
    ```

    Add `auth sufficient pam_sss_gss.so` as the first `auth` line in `/etc/pam.d/sudo` and `/etc/pam.d/sudo-i`, then `systemctl restart sssd`. Without a passkey ticket, sudo asks for a password that admin accounts do not have: sudo is denied. Test the indicator name `passkey` with `sudo -l` on the first server.
5. **SSH:** `ipa-client-install` sets up `AuthorizedKeysCommand /usr/bin/sss_ssh_authorizedkeys` and GSSAPI. Additionally set `PasswordAuthentication no` and `KbdInteractiveAuthentication no`.
6. **Other groups** (e.g. developers) get their own HBAC rules on their own host groups, not `admins`.
7. **Service account for automation:** a dedicated IPA user with an SSH key (`ipa user-mod svc-ansible --sshpubkey="$(cat key.pub)"`), sudo only for the commands it needs; if passwordless, then via `ipa sudorule-add-option <rule> --sudooption='!authenticate'` on that rule only.
8. **Local accounts:** remove or lock all except one console break-glass account.

## Step 10: Acceptance

The rollout is complete when the CIS scan shows only the documented deviations and every row of the test matrix gives its expected result.

> For recurring scans, content updates through the air gap and the Rocky OVAL caveat, see the [OpenSCAP tutorial](openscap-airgap-tutorial-en.md) and the tooling in [`scap/`](../scap/).

**CIS scan with tailoring.** Rules that FreeIPA necessarily violates are deselected in a tailoring file and justified in "Deliberate deviations". The first scan after installing IPA shows which ones (typically: remove DNS server and web server, disable GSSAPI for SSH).

The tailoring is maintained in Git, not written by hand on the server: the deviations of all IPA servers are in [`tailoring/roles/freeipa-server.yaml`](../tailoring/roles/freeipa-server.yaml), host-specific ones in [`tailoring/hosts/ipa1.yaml`](../tailoring/hosts/ipa1.yaml), and the generated table for the acceptance is [`tailoring/reports/ipa1.md`](../tailoring/reports/ipa1.md). Build and install the released file as described in [`tailoring/README.md`](../tailoring/README.md), then:

```
oscap xccdf eval --tailoring-file /etc/scap/tailoring.xml \
  --profile xccdf_org.ssgproject.content_profile_freeipa_server_cis \
  --report /root/cis-acceptance.html /usr/share/xml/scap/ssg/content/ssg-rl9-ds.xml
```

If the first scan shows further rules FreeIPA cannot meet, add them to the YAML file through a reviewed change (README, step 2), not with a local `autotailor` call.

Scan only, no `--remediate`. Fix individual findings by hand, then run `ipa-healthcheck`: it also reports wrong file permissions that stricter settings (e.g. `umask 027`) can cause.

**Test matrix**

| Test | Expected |
| --- | --- |
| Workstation login with key and PIN, then `klist` | Ticket for `mmuster@IPA.INTERN.EXAMPLE.DE` |
| Login as `mmuster` with a password | rejected |
| Open the web UI in the workstation's Firefox | signed in without input |
| `ssh srv01`, then `sudo -i` | no prompt, root shell |
| `ssh srv01` with SSH key and no ticket, then `sudo -i` | sudo denied |
| Developer account via SSH to `ipa1` | rejected (HBAC) |
| `ldapsearch -x -H ldap://ipa1.ipa.intern.example.de -b dc=ipa,dc=intern,dc=example,dc=de` | no entries |
| `ipa1` off, `kinit` and `ssh srv01` from the workstation | works via `ipa2`/`ipa3` |
| Reboot an IPA VM | boots without passphrase (vTPM) |
| `ipa-healthcheck --failures-only` on all servers | no findings |
| `ipa-restore` of the latest backup on an isolated test VM | domain complete, login works |

## Step 11: Operations

| Task | Interval | How |
| --- | --- | --- |
| Updates | monthly, security updates immediately | Snapshot channels `testing`/`production` and `20-ipa-update.sh` from [`update/`](../update/), replicas one after another |
| AIDE database | after every update | `aide --check`, then `aide --update` and adopt the new database |
| Test backup restore | quarterly | `ipa-restore` on an isolated test VM |
| Certificates | monthly | `getcert list` on all servers; certmonger renews automatically, the health check reports problems |
| Health check results | daily (automatic) | Monitoring evaluates `/var/log/ipa/healthcheck/` |
| Admin accounts and keys | every six months | Review members of `admins`, reconcile registered passkeys per account |
| Break-glass account | yearly | Check the seal, test login, set and reseal a new password |

**Lost key:** `ipa user-remove-passkey mmuster <mapping>` removes it (the mapping is shown by `ipa user-show mmuster --all`). The admin keeps working with the spare key; a new spare key is registered.

**Leaver:** `ipa user-disable <account>` blocks immediately on all servers; tickets already issued remain valid until they expire (max. 10 hours).

**Audit rules:** the CIS profile makes them immutable (`-e 2`). New rules take effect only after a reboot.

**Emergencies**

- *One replica broken:* on a healthy server run `ipa server-del <name>`, rebuild the VM following steps 2 to 4, repeat step 6. Do not roll back to a snapshot.
- *All servers lost:* new VM following steps 2 to 4, `ipa-restore` from the latest full backup, then rebuild the replicas.
- *Time source down:* chrony keeps time accurate enough for a few days; alert in monitoring when a source is missing.
- *Major version (Rocky 9 → 10):* no in-place upgrade. Set up new replicas on 10, move the roles (CA renewal, CRL), remove the old servers with `ipa server-del`.

## Step 12: Connect applications via LDAP (GitLab, Artifactory)

GitLab and Artifactory authenticate against FreeIPA's LDAP. Each application has its own bind account and admits only members of its FreeIPA group. Initially for test users only.

1. **Groups and test users** (GitLab requires an email address):

    ```
    ipa group-add gitlab-users
    ipa group-add artifactory-users
    ipa user-add test1 --first=Test --last=One --email=test1@intern.example.de --password
    ipa group-add-member gitlab-users --users=test1
    ipa group-add-member artifactory-users --users=test1
    ```

    Test users go into these groups only. Because of the HBAC rules from step 7 they cannot log in to any server.
2. **One bind account per application** (the same with `uid=artifactory` for Artifactory). The 2038 expiry date keeps the password from expiring:

    ```
    ldapmodify -x -D "cn=Directory Manager" -W <<'EOF'
    dn: uid=gitlab,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de
    changetype: add
    objectclass: account
    objectclass: simplesecurityobject
    uid: gitlab
    userPassword: <long random password>
    passwordExpirationTime: 20380119031407Z
    nsIdleTimeout: 0
    EOF
    ```
3. **GitLab** in `/etc/gitlab/gitlab.rb`, then `gitlab-ctl reconfigure` and `gitlab-rake gitlab:ldap:check`. Copy `/etc/ipa/ca.crt` as `ipa-ca.crt` to `/etc/gitlab/trusted-certs/`.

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
        'password' => '<password>',
        'base' => 'cn=users,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de',
        'user_filter' => '(memberOf=cn=gitlab-users,cn=groups,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de)',
        'attributes' => { 'username' => ['uid'], 'email' => ['mail'], 'name' => 'cn' },
        'active_directory' => false
      }
    }
    ```

    LDAP sign-in is available in all GitLab tiers, group sync only in Premium and Ultimate ([GitLab docs](https://docs.gitlab.com/administration/auth/ldap/ldap_synchronization/)). In Free, `user_filter` decides who may sign in; permissions in GitLab are assigned by hand. Use SSH keys or personal access tokens for Git, not the LDAP password.
4. **Artifactory** under Authentication Providers → LDAP (path depends on the version); import the IPA CA certificate into Artifactory's truststore first:

    | Field | Value |
    | --- | --- |
    | LDAP URL | `ldaps://ipa1.ipa.intern.example.de:636/dc=ipa,dc=intern,dc=example,dc=de` |
    | Search Filter | `(&(uid={0})(memberOf=cn=artifactory-users,cn=groups,cn=accounts,dc=ipa,dc=intern,dc=example,dc=de))` |
    | Search Base | `cn=users,cn=accounts` |
    | Manager DN | `uid=artifactory,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de` |
    | Email Attribute | `mail` |

    Only Artifactory Pro imports LDAP groups, not OSS. With Pro: group base `cn=groups,cn=accounts`, member attribute `member`, name `cn`, group names in lower case only ([JFrog docs](https://docs.jfrog.com/administration/reference/ldap)).
5. **Availability:** both applications only query `ipa1` here. Add a second server (`ipa2`) where the application supports it.
6. **Passkey admins** have no password and cannot sign in via LDAP. They get separate accounts with a password for GitLab and Artifactory.

## Step 13: Connect Proxmox via LDAP

Proxmox gets an LDAP realm `ipa` that syncs users and groups from FreeIPA; Proxmox permissions are bound to the FreeIPA groups. Because the IPA VMs themselves run on Proxmox, `root@pam` stays as break-glass access: if FreeIPA is down, LDAP login stops working.

1. **Groups and bind account in FreeIPA:** create groups `proxmox-admins` and `proxmox-operators`, bind account `uid=proxmox,cn=sysaccounts,cn=etc,…` as in step 12.
2. **Separate Proxmox accounts for passkey admins:** passkey accounts have no password and cannot sign in via LDAP. Admins therefore get a second FreeIPA account with a password (e.g. `mmuster-pve`) that is only in the Proxmox groups, and protect it in Proxmox with WebAuthn (FIDO2 key) as second factor (item 6).
3. **IPA CA on the Proxmox nodes:** copy `/etc/ipa/ca.crt` from an IPA server to `/etc/pve/priv/ipa-ca.crt`. The cluster file system distributes it to all nodes.
4. **Create the realm** (on one node, applies to the whole cluster):

    ```
    BASE=dc=ipa,dc=intern,dc=example,dc=de
    pveum realm add ipa --type ldap \
      --server1 ipa1.ipa.intern.example.de --server2 ipa2.ipa.intern.example.de \
      --port 636 --mode ldaps --verify 1 --capath /etc/pve/priv/ipa-ca.crt \
      --base_dn cn=users,cn=accounts,$BASE --user_attr uid \
      --bind_dn uid=proxmox,cn=sysaccounts,cn=etc,$BASE --password '<password>' \
      --filter "(|(memberOf=cn=proxmox-admins,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-operators,cn=groups,cn=accounts,$BASE))" \
      --group_dn cn=groups,cn=accounts,$BASE --group_name_attr cn \
      --group_filter '(|(cn=proxmox-admins)(cn=proxmox-operators))' \
      --sync_attributes email=mail,firstname=givenName,lastname=sn \
      --sync-defaults-options 'scope=both,enable-new=1,remove-vanished=acl;entry;properties'
    ```
5. **Sync and grant permissions.** Proxmox appends the realm name to synced groups (`proxmox-admins-ipa`):

    ```
    pveum realm sync ipa --dry-run 1      # preview first
    pveum realm sync ipa
    pveum acl modify / --groups proxmox-admins-ipa --roles Administrator
    pveum acl modify /vms --groups proxmox-operators-ipa --roles PVEVMUser
    ```

    Then set up a regular sync job under Datacenter → Permissions → Realms (e.g. hourly), so that disabled FreeIPA accounts also disappear from Proxmox.
6. **Second factor:** set the WebAuthn settings under Datacenter → Options (ID = the name under which the Proxmox UI is accessed). Each admin then registers their key under Datacenter → Permissions → Two Factor.
7. **Break-glass `root@pam`:** long password plus WebAuthn, sealed like the FreeIPA break-glass account. Test a login while all IPA servers are off.
8. **Test:** sign in as `mmuster-pve@ipa` with password and key; a FreeIPA account outside the Proxmox groups is rejected; after `ipa user-disable mmuster-pve` and a sync, login is no longer possible.

The Proxmox UI (port 8006) is reachable only from the admin VLAN. Unlike FreeIPA, a firewall works here because no clients need access.

## Deliberate deviations and open items

FreeIPA is itself a DNS, web and LDAP server and therefore necessarily violates some CIS rules. Each deviation is listed here with reason and compensation; this table is part of the acceptance.

| CIS rule (paraphrased) | Reason | Compensation |
| --- | --- | --- |
| Do not install a DNS server (`bind`) | FreeIPA's integrated DNS | Reachable only from known networks, no forwarding to the outside |
| Do not install a web server (`httpd`) | FreeIPA's API and web UI | Firewall to known networks, admin accounts passkey-only |
| Do not run an LDAP server | FreeIPA's directory (389-DS) | Anonymous queries off, LDAPS, permissions via RBAC |
| Disable GSSAPI for SSH (if in the profile) | Kerberos single sign-on for admins | Tickets max. 10 hours, issued via passkey only |

**Open, to verify during the first build**

- [ ] Confirm the indicator name `passkey` in `pam_gssapi_indicators_map` with `sudo -l` (step 9).
- [ ] Test passkey login at the graphical login screen of the chosen workstation distribution; the path is documented for Rocky/Fedora, less so for Ubuntu.
- [ ] Watch the first IPA installation on a CIS-hardened VM (`noexec` on `/tmp`, `umask`) and record findings here.
- [ ] Check the default `BLOCK_RPCS` of the QEMU guest agent on Rocky (step 4).
- [ ] On Ubuntu 26.04 clients: confirm that `sudo -l` lists FreeIPA rules after switching to `sudo.ws`, and whether `pam_sss_gss` works with sudo-rs if you keep it (step 9).
- [ ] Set up client-side encryption of Proxmox backups, keep the key offline (step 2).
- [ ] Verify the option names of `pveum realm add` against `man pveum` of the Proxmox version in use (step 13).

## Sources

- [Red Hat: Passkey authentication in IdM (RHEL 10)](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/html/managing_idm_users_groups_hosts_and_access_control_rules/enabling-passkey-authentication-in-idm-environment)
- [Red Hat: GSSAPI for sudo and authentication indicators](https://docs.redhat.com/zh-cn/documentation/Red_Hat_Enterprise_Linux/10/html/managing_idm_users_groups_hosts_and_access_control_rules/enabling-gssapi-authentication-and-enforcing-kerberos-authentication-indicators-for-sudo-on-an-idm-client)
- [FreeIPA 4.11 release notes (passkeys, web UI limits)](https://www.freeipa.org/release-notes/4-11-0-beta.html)
- [Red Hat: SCAP Security Guide profiles in RHEL 9](https://docs.redhat.com/ja/documentation/red_hat_enterprise_linux/9/html/security_hardening/scap-security-guide-profiles-supported-in-rhel-9_scanning-the-system-for-configuration-compliance-and-vulnerabilities)
- [CIS hardening of Rocky Linux 9 with OpenSCAP](https://mtask.github.io/2023/09/09/cis-openscap-rl9.html)
- [Ubuntu package sssd-passkey](https://packages.ubuntu.com/oracular/sssd-passkey)
- [GitLab: LDAP synchronization](https://docs.gitlab.com/administration/auth/ldap/ldap_synchronization/)
- [JFrog: LDAP](https://docs.jfrog.com/administration/reference/ldap)
