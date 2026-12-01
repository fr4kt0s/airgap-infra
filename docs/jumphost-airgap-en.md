# Jump host for the Proxmox web UI and admin SSH

As of: 2026-12-01 · Related: [Ubuntu hardening guide](ubuntu-hardening-en.md), [Proxmox guide](proxmox-airgap-rollout-en.md), [FreeIPA guide](freeipa-airgap-rollout-en.md), tailoring role [`jumphost`](../tailoring/roles/jumphost.yaml)

This guide builds a hardened Ubuntu Server 26.04 jump host (bastion) as the only way into the management network: the Proxmox VE and PBS web UIs, and SSH to the nodes and, in a second phase, to all servers. Admins keep working on their passkey workstations; the jump host only relays TCP connections and never sees a password, a private key or a Kerberos ticket.

The host is built like `apps1` in the [Ubuntu hardening guide](ubuntu-hardening-en.md) (steps 3–6). This guide lists what is different for a jump host and adds the jump-specific parts: SSH forwarding rules, MFA enforcement, the three firewall layers, the audit trail and the emergency access.

Two ways to build it:

- **Self-contained, unattended (recommended to start):** [`jumphost/`](../jumphost/README.md) builds an autoinstall seed from one config file. The host has local accounts with FIDO2 SSH keys and needs nothing but the internal APT mirror: no FreeIPA, no DNS. See [Unattended installation](#unattended-installation) in step 3.
- **Integrated with FreeIPA:** the same host, then joined to FreeIPA for central accounts and Kerberos with passkey tickets (step 4). Take this path once FreeIPA runs; the emergency access (step 12) never depends on it.

## Decisions taken

| Topic | Decision | Day-to-day consequence |
| --- | --- | --- |
| Access model | SSH relay only: `ProxyJump` for SSH, SOCKS tunnel for the web UIs; the browser runs on the admin workstation | WebAuthn in Proxmox keeps working with the key plugged into the workstation; no browser, no GUI and no credentials on the jump host |
| Network | Jump hosts in their own VLAN; the management VLAN accepts 8006/8007/22 only from the jump hosts | Admin workstations can no longer reach Proxmox directly; a jump host outage needs the console/BMC path |
| Redundancy | Two jump hosts (`jump1`, `jump2`) on different Proxmox nodes | One can be patched or rebuilt while the other is in use |
| Authentication | Kerberos (GSSAPI) with a passkey-issued ticket, enforced by the KDC through an authentication indicator on the jump host; FIDO2 SSH keys (`ed25519-sk`) as fallback | A password-only ticket or a plain SSH key is rejected; nobody has a password on the jump host |
| Shell access | No shell for normal users (`jump-users`); shell and sudo only for the few jump host admins (`jump-admins`) | A stolen account can open the allowed tunnels, but cannot run code on the jump host |
| Allowed targets | Fixed list in `sshd` (`PermitOpen`) **and** in the jump host's outbound nftables rules | A new target is a reviewed change in two places |
| Audit trail | sshd at `VERBOSE`, every outbound connection logged with the user's UID, auditd, all forwarded to the log server | "Who opened the Proxmox UI on pve2 at 14:03" can be answered from the log server alone |
| Baseline | CIS Level 2 Server via OpenSCAP, tailoring role `jumphost` | Deviations (SSH forwarding, GSSAPI, nftables instead of ufw) are documented in Git |
| Guacamole / browser on the jump host | Not used (see [Alternatives](#alternatives-not-chosen)) | Admin workstations must be able to run `ssh` and Firefox, which they already do |

**Example values**

| Item | Value |
| --- | --- |
| Jump hosts | `jump1.intern.example.de` = `10.15.0.10`, `jump2.intern.example.de` = `10.15.0.11` |
| Jump host VLAN | VLAN 15, `10.15.0.0/24` |
| Admin workstations | admin client VLAN, `10.12.0.0/24` (see note below) |
| Management VLAN | `10.10.0.0/24`: `pve1`–`pve3` .11–.13, `pbs1` .21, Checkmk .60 (as in the Proxmox guide) |
| Server networks | `10.20.0.0/16` (FreeIPA `10.20.0.11`–`.13`, `apps1` `10.20.1.10`, …) |
| Internal mirror / log server / SMTP relay | `10.20.0.30` / `10.20.0.31` / `10.20.0.32` (as in the Ubuntu guide) |
| FreeIPA groups | `jump-users` (may use the jump hosts), `jump-admins` (administer them) |

**Admin VLAN vs. management VLAN.** The other guides use one admin VLAN `10.10.0.0/24` for both the admin workstations and the management interfaces of the infrastructure. A jump host only adds protection if the two are separated: the workstations (which run a browser, a mail client and office documents) move to their own VLAN, here `10.12.0.0/24`, and the management VLAN keeps only infrastructure. If that is not possible yet, build the jump hosts anyway and start with step 6 layer 3 later.

## Step 1: Planning

### Why an SSH relay and not a remote desktop

The Proxmox and PBS logins require WebAuthn (Proxmox guide, step 8). WebAuthn binds the FIDO2 key to the browser's origin (`https://pve1.intern.example.de:8006`) and needs the key on the machine that runs the browser. That decides the design:

| | A: SSH relay (chosen) | B: Guacamole / RDP gateway | C: Browser on the jump host (X11/Wayland forwarding) |
| --- | --- | --- | --- |
| Where the browser runs | admin workstation | jump host or a desktop behind it | jump host |
| WebAuthn with the admin's key | works unchanged | not passed through by Guacamole; RDP WebAuthn redirection only Windows-to-Windows | needs USB forwarding of the key |
| Software on the jump host | `sshd` only | Tomcat/Java web app, `guacd`, database, TLS front end | GUI stack, browser |
| Credentials on the jump host | none (no agent or ticket forwarding) | session credentials pass through it | browser profile with session cookies |
| Session recording | connection log per user; shell sessions of `jump-admins` | full screen recording | screen recording possible |
| Attack surface | small | large | large |

Option A gives the strongest result with the least software. Guacamole's main advantage, video recording of web sessions, is replaced by Proxmox's own audit trail (task log and access log per user) together with the jump host's connection log; see step 8.

### Traffic flows

```
 admin workstation             jump1 / jump2                 management VLAN
 10.12.0.0/24                  10.15.0.0/24                  10.10.0.0/24
 ┌───────────────────┐  ssh   ┌──────────────────┐  tcp      ┌──────────────────────┐
 │ Firefox ─ SOCKS ──┼──22───▶│ sshd (relay only)├──8006────▶│ pve1–3 web UI / API  │
 │ ssh -J ───────────┼──22───▶│ PermitOpen list  ├──8007────▶│ pbs1 web UI          │
 │ FIDO2 key + PIN   │        │ nftables output  ├──22──────▶│ pve/pbs SSH          │
 └───────────────────┘        └──────────────────┘  22 ─────▶  servers 10.20.0.0/16 (phase 2)
```

Inside the SSH connection, the workstation talks TLS directly to `pveproxy` and SSH directly to the target. The jump host sees only encrypted streams and cannot read or change them.

### Firewall matrix (central firewall between the VLANs)

| From | To | Port | Purpose |
| --- | --- | --- | --- |
| admin workstations `10.12.0.0/24` | `jump1`, `jump2` | 22/TCP | SSH to the jump hosts |
| `jump1`, `jump2` | `pve1`–`pve3`, `pbs1` | 8006, 8007, 22/TCP | Web UIs, SSH to nodes |
| `jump1`, `jump2` | servers `10.20.0.0/16` | 22/TCP | SSH to servers (phase 2) |
| `jump1`, `jump2` | FreeIPA | 53, 88, 464 TCP/UDP; 389, 636, 80, 443 TCP | DNS, Kerberos, LDAP, enrollment, certificates |
| `jump1`, `jump2` | NTP, mirror, log server, SMTP | 123/UDP, 80, 514, 25/TCP | Base services |
| Checkmk `10.10.0.60` | `jump1`, `jump2` | 6556/TCP | Monitoring |
| admin workstations | management VLAN | any | **denied** |
| anything else | `jump1`, `jump2` | any | **denied** |

The jump hosts have one network interface. Do not make them dual-homed (one leg in each VLAN): a dual-homed host bypasses the central firewall, and a compromise of the host becomes a compromise of the boundary.

### Rollout phases

1. **Phase 1:** Proxmox VE and PBS web UIs and SSH to the nodes only through the jump hosts (this guide).
2. **Phase 2:** SSH to all servers through the jump hosts. In the other guides, replace the admin VLAN as SSH source (`define ADMIN = 10.10.0.0/24` in the Ubuntu guide, firewalld zone in the FreeIPA guide, `ListenAddress` access) with the two jump host IPs.

The FreeIPA web UI stays directly reachable on 443 because clients need the same port for enrollment and certificates (FreeIPA guide, step 1).

### Break-glass path

The jump hosts run as VMs on the cluster they protect. When the cluster or both jump hosts are down, access goes through the out-of-band network (BMC consoles of the nodes) from a dedicated break-glass workstation. Set this up and test it (step 12) **before** you remove direct access in step 6.

## Step 2: Create the Proxmox VM

A jump host needs little: 2 vCPUs, 4 GB RAM, one system disk, no data disk.

```
qm create 150 --name jump1 --ostype l26 --machine q35 \
  --bios ovmf --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=1 \
  --cpu x86-64-v3 --cores 2 --memory 4096 \
  --scsihw virtio-scsi-single --scsi0 vm-ceph:40,iothread=1,discard=on \
  --net0 virtio,bridge=vmbr0,tag=15,firewall=1 \
  --rng0 source=/dev/urandom --agent enabled=1 --serial0 socket \
  --ide2 cephfs:iso/ubuntu-26.04-live-server-amd64.iso,media=cdrom --boot 'order=scsi0;ide2'
```

- **`--serial0 socket`** gives a text console that root on the Proxmox node can open with `qm terminal 150` without the web UI. It is the emergency path into the jump host when the web UI is unreachable (step 12); the unattended installation enables a login prompt on it.

- **`jump2`** as VM 151 with `10.15.0.11`. Keep the two on different nodes with an HA rule like the FreeIPA VMs (Proxmox guide, step 9): a negative resource affinity rule for `vm:150` and `vm:151`.
- **Proxmox firewall** on the VM NIC: inbound 22 from `10.12.0.0/24`, 6556 from `10.10.0.60`; IP filter (`ipfilter: 1`) so the VM can only use its own IP; MAC filter on.
- **No USB, no audio, no SPICE, no clipboard.** Console via noVNC only.
- **No snapshot-based "repair".** A jump host is rebuilt from the autoinstall file instead of restored, because it holds no data. Back up only the configuration (it is in Git or Ansible) and keep the PBS backup for forensics.

## Step 3: Install and base hardening

### Unattended installation

[`jumphost/10-build-autoinstall.sh`](../jumphost/10-build-autoinstall.sh) turns one config file into an Ubuntu autoinstall seed (`user-data`, `meta-data` and a `CIDATA` ISO, the NoCloud format the Ubuntu installer reads). The installer then partitions, installs, hardens and powers off without questions. Build and install steps: [`jumphost/README.md`](../jumphost/README.md).

It implements the points of this step and of steps 5, 6 and 8 for a self-contained host:

| Area | Unattended installation | Differs from the FreeIPA variant |
| --- | --- | --- |
| Accounts | local: `breakglass` (console only), `jump-admins` (shell, sudo with password), `jump-users` (tunnel only) | FreeIPA groups and HBAC (step 4) |
| SSH authentication | FIDO2 keys with PIN (`ed25519-sk`, `verify-required`), keys root-owned in `/etc/ssh/authorized_keys/<user>` | Kerberos with passkey ticket, keys from FreeIPA |
| Target names | `/etc/hosts`, generated from the same list as `PermitOpen` and the nftables rules | FreeIPA DNS |
| sshd, nftables, sysctl, modules, auditd, journald, AIDE | as in steps 3, 5, 6, 8 | same |
| Dependencies | internal APT mirror; NTP and log server by IP | plus FreeIPA |

The FIDO2 key with PIN is a multi-factor authenticator on its own (possession of the key and knowledge of the PIN, checked by the key), so the self-contained host keeps the MFA requirement without FreeIPA.

### Differences to the Ubuntu hardening guide

Whether installed unattended or by hand, the host follows the [Ubuntu hardening guide](ubuntu-hardening-en.md), steps 3 and 4, with the following differences.

1. **Disk layout:** one 40 GB disk, no `/srv/containers`.

    | Mount | Size | Options |
    | --- | --- | --- |
    | `/boot/efi` | 1 GB | `umask=0077` |
    | `/boot` | 2 GB | `nodev,nosuid,noexec` |
    | `/` | 12 GB | – |
    | `/home` | 2 GB | `nodev,nosuid,noexec` |
    | `/tmp` | 2 GB | `nodev,nosuid,noexec` |
    | `/var` | 6 GB | `nodev,nosuid` |
    | `/var/tmp` | 2 GB | `nodev,nosuid,noexec` |
    | `/var/log` | 6 GB | `nodev,nosuid,noexec` |
    | `/var/log/audit` | 5 GB | `nodev,nosuid,noexec` |
    | swap | 2 GB | – |

    `noexec` on `/home` is possible here, unlike on an application server: nobody needs to run their own programs on a jump host.
2. **Packages.** Remove the same packages as in the Ubuntu guide, step 4.2, and additionally everything that would let a user build or fetch tools on the host:

    ```
    apt purge -y gcc g++ make build-essential python3-pip git curl wget \
                 netcat-openbsd netcat-traditional nmap socat telnet ftp tcpdump 2>/dev/null || true
    apt autoremove --purge -y
    ```

    Check afterwards that no browser, no X server and no desktop packages are installed: `dpkg -l | grep -Ei 'xserver|xorg|wayland|firefox|chromium|gdm|lightdm'` must be empty.
3. **No container runtime.** Skip steps 7–10 of the Ubuntu guide completely.
4. **Kernel parameters:** the file from the Ubuntu guide, step 4.5, unchanged; `net.ipv4.ip_forward = 0` is mandatory. A jump host relays connections in user space (`sshd`), never as a router.
5. **Kernel modules:** the list from the Ubuntu guide, step 4.6, plus the container modules, which are not needed here:

    ```
    install overlay /bin/false
    install br_netfilter /bin/false
    install veth /bin/false
    ```
6. **AppArmor** enforcing, as in the Ubuntu guide.
7. **Session timeout for shells** (only `jump-admins` get one): `/etc/profile.d/99-tmout.sh` with `readonly TMOUT=900; export TMOUT`.
8. **Unattended upgrades** for the security pocket, as in the Ubuntu guide step 4.14, but without the container blacklist. Never reboot automatically; reboot one jump host at a time (step 11).

SSH (Ubuntu guide step 4.3), nftables (4.4) and auditd (4.9) are replaced by steps 5, 6 and 8 of this guide.

## Step 4: FreeIPA, groups and MFA enforcement

The jump hosts are FreeIPA clients. Only members of two groups get in, and only with a Kerberos ticket that was issued after a passkey login.

1. **Enroll** both hosts with a one-time password, as in the Ubuntu guide step 6.1:

    ```
    # on an admin workstation
    ipa host-add jump1.intern.example.de --random
    ipa host-add jump2.intern.example.de --random
    ipa hostgroup-add jump-hosts
    ipa hostgroup-add-member jump-hosts --hosts={jump1,jump2}.intern.example.de
    # on each jump host
    apt install freeipa-client
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --password='<one-time password>'
    ```
2. **Groups and HBAC:**

    ```
    ipa group-add jump-users  --desc "May tunnel through the jump hosts"
    ipa group-add jump-admins --desc "Administer the jump hosts (shell + sudo)"
    ipa group-add-member jump-users --users=mmuster
    ipa group-add-member jump-admins --users=mmuster
    ipa hbacrule-add jump-access
    ipa hbacrule-add-user jump-access --groups={jump-users,jump-admins}
    ipa hbacrule-add-host jump-access --hostgroups=jump-hosts
    ipa hbacrule-add-service jump-access --hbacsvcs=sshd
    ```

    Members are the people, not their Proxmox password accounts: `mmuster` uses the jump host, `mmuster-pve` logs in to Proxmox (Proxmox guide, step 8). Keep `jump-admins` to two or three people. `allow_all` is already disabled (FreeIPA guide).
3. **Require a passkey ticket (MFA) for SSH to the jump hosts.** Set the authentication indicator on the host principals. The KDC then issues a service ticket for `host/jump1…` only from a TGT that was obtained with a passkey:

    ```
    ipa host-mod jump1.intern.example.de --auth-ind=passkey
    ipa host-mod jump2.intern.example.de --auth-ind=passkey
    ```

    This is enforced centrally by the KDC, not by the jump host: a compromised jump host cannot relax it. Test both ways:

    ```
    # on a workstation, after passkey login
    klist -e                      # TGT present
    ssh jump1.intern.example.de   # must succeed (as a jump-admin; jump-users get "This account is currently not available")
    # with a password-only ticket (e.g. the 'admin' account)
    kinit admin && ssh -o PreferredAuthentications=gssapi-with-mic jump1.intern.example.de   # must fail
    ```
4. **Fallback: FIDO2 SSH keys.** For an admin whose workstation cannot get a passkey ticket (e.g. during an IPA problem while IPA is still reachable for LDAP), allow hardware-backed SSH keys with PIN. On the workstation:

    ```
    ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:jump -C "mmuster jump"
    ipa user-mod mmuster --sshpubkey="$(cat ~/.ssh/id_ed25519_sk.pub)"
    ```

    The jump host reads the key from FreeIPA (`sss_ssh_authorizedkeys`, configured by `ipa-client-install`) and accepts only `sk-` key types with user verification (step 5). Plain software keys are rejected.
5. **sudo** only for `jump-admins`, with the passkey ticket as in the Ubuntu guide step 6.2 (variant A with a FreeIPA sudo rule limited to host group `jump-hosts` and group `jump-admins`, or variant B with a local file containing only `%jump-admins ALL=(ALL:ALL) ALL`). `jump-users` never get sudo.
6. **Local break-glass account** in the local group `breakglass`, password sealed, console login only (it is not in `AllowGroups` for SSH unless you decide otherwise; see step 5).
7. **Ticket lifetime:** the 10-hour maximum from the FreeIPA guide applies. When someone leaves, disable the account and end their sessions on both jump hosts (step 11), because an existing ticket and an open SSH connection stay valid until they expire.

## Step 5: SSH daemon for a jump host

Disable socket activation as in the Ubuntu guide (`systemctl disable --now ssh.socket; systemctl enable --now ssh.service`), then replace the hardening file with this one.

`/etc/ssh/sshd_config.d/00-jumphost.conf` (on `jump2` with its own `ListenAddress`):

```
ListenAddress 10.15.0.10
Banner /etc/issue.net
LogLevel VERBOSE

# Authentication: Kerberos with passkey ticket, or FIDO2 key with PIN. No passwords, no root.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
GSSAPIAuthentication yes
GSSAPICleanupCredentials yes
PubkeyAuthentication yes
PubkeyAcceptedAlgorithms sk-ssh-ed25519@openssh.com,sk-ecdsa-sha2-nistp256@openssh.com
PubkeyAuthOptions verify-required
AllowGroups jump-users jump-admins
MaxAuthTries 3
LoginGraceTime 30
MaxStartups 10:30:60
MaxSessions 4

# Relay only: local forwarding to a fixed list of targets, nothing else.
AllowTcpForwarding local
PermitOpen pve1.intern.example.de:8006 pve2.intern.example.de:8006 pve3.intern.example.de:8006 pbs1.intern.example.de:8007 *:22
PermitListen none
AllowAgentForwarding no
AllowStreamLocalForwarding no
X11Forwarding no
PermitTunnel no
GatewayPorts no
PermitUserEnvironment no
PermitUserRC no

# No shell for normal users. Tunnels (-N, -J, -D) need no session, so they still work.
PermitTTY no
ForceCommand /usr/sbin/nologin

# Dead peers and idle connections
ClientAliveInterval 15
ClientAliveCountMax 3
UnusedConnectionTimeout 5m
ChannelTimeout session=15m

Match Group jump-admins
    PermitTTY yes
    ForceCommand none
```

Notes:

- **`PermitOpen` compares the requested host name as a string.** It does not resolve it. Admins must use the names in the list (they do anyway, because WebAuthn needs the name), and the browser must resolve names through the tunnel (step 7). A request for `10.10.0.11:8006` is refused.
- **`*:22`** allows SSH to any host from the SSH side; the jump host's outbound nftables rules (step 6) limit it to the management and server networks. Phase 1 can use an explicit list instead (`pve1.intern.example.de:22 …`).
- **`DisableForwarding` is not set** although CIS Level 2 asks for it: forwarding is the purpose of the host. `AllowTcpForwarding local` plus `PermitOpen` is the compensating control; see the tailoring role.
- **`LogLevel VERBOSE`** logs the key fingerprint or Kerberos principal of every login. CIS accepts `INFO` or `VERBOSE`; the SSG rule checks only for `INFO`, hence a documented deviation.
- **`ForceCommand none`** in the `Match` block lifts the forced command for `jump-admins`. `/usr/sbin/nologin` prints "This account is currently not available" to `jump-users` who try to open a shell.
- **Cryptography:** keep the Ubuntu 26.04 OpenSSH defaults (they prefer the post-quantum hybrid key exchange). If the first scan flags `sshd_use_strong_kex`, `sshd_use_strong_ciphers` or `sshd_use_strong_macs`, set `KexAlgorithms`, `Ciphers` and `MACs` to the values in the scan report rather than adding deviations.

Check and apply, with a second session open:

```
sshd -t && systemctl restart ssh
sshd -T -C user=mmuster,host=ws1,addr=10.12.0.50 | grep -Ei 'permitopen|forcecommand|permittty|allowtcpforwarding'
```

## Step 6: Firewalls in three layers

Each layer alone would suffice in theory. Together they make one misconfiguration harmless.

### Layer 1: central firewall

Implement the matrix from step 1 between VLAN 12, VLAN 15, the management VLAN and the server networks. Log denied attempts from the admin client VLAN to the management VLAN; they show a workstation that still tries the old path.

### Layer 2: nftables on the jump host

Inbound only SSH and Checkmk. Outbound only the base services and the allowed targets, and every new connection to a target is logged with the UID of the process that opened it. Because `sshd` opens forwarded connections in the user's own post-authentication process, that UID identifies the person.

`/etc/nftables.conf`:

```
#!/usr/sbin/nft -f
flush ruleset

define SELF     = 10.15.0.10                      # jump2: 10.15.0.11
define ADMINWS  = 10.12.0.0/24
define CHECKMK  = 10.10.0.60
define IPA      = { 10.20.0.11, 10.20.0.12, 10.20.0.13 }
define REPO     = 10.20.0.30
define LOG      = 10.20.0.31
define SMTP     = 10.20.0.32
define PVE      = { 10.10.0.11, 10.10.0.12, 10.10.0.13 }
define PBS      = 10.10.0.21
define SERVERS  = 10.20.0.0/16                    # phase 2

table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        iif lo accept
        ct state established,related accept
        ct state invalid drop
        ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 10/second accept
        ip saddr $ADMINWS ip daddr $SELF tcp dport 22 ct state new limit rate over 30/minute drop
        ip saddr $ADMINWS ip daddr $SELF tcp dport 22 accept
        ip saddr $CHECKMK ip daddr $SELF tcp dport 6556 accept
        log prefix "nft-in-drop: " limit rate 5/minute drop
    }
    chain forward {
        type filter hook forward priority filter; policy drop;
    }
    chain output {
        type filter hook output priority filter; policy drop;
        oif lo accept
        ct state established,related accept
        # Base services
        ip daddr $IPA tcp dport { 53, 80, 88, 389, 443, 464, 636 } accept
        ip daddr $IPA udp dport { 53, 88, 464 } accept
        udp dport 123 accept
        ip daddr $REPO tcp dport 80 accept
        ip daddr $LOG tcp dport 514 accept
        ip daddr $SMTP tcp dport 25 accept
        # Relayed admin connections, one log line per connection with the user's UID
        ip daddr $PVE tcp dport { 8006, 22 } ct state new log prefix "jump-fwd: " flags skuid accept
        ip daddr $PBS tcp dport { 8007, 22 } ct state new log prefix "jump-fwd: " flags skuid accept
        ip daddr $SERVERS tcp dport 22 ct state new log prefix "jump-fwd: " flags skuid accept
        log prefix "nft-out-drop: " flags skuid limit rate 5/minute drop
    }
}
```

`systemctl enable --now nftables`. The log lines contain `UID=<number>`; `getent passwd <number>` on any FreeIPA client turns it into the user name. For phase 1 only, remove the `$SERVERS` line.

### Layer 3: Proxmox VE and PBS accept only the jump hosts

This change locks out every admin who still works directly from the management VLAN. Keep a BMC console session to one node open and change it in two steps.

1. **Add the jump hosts** to the existing `management` IP set in `/etc/pve/firewall/cluster.fw` (Proxmox guide, step 6), and the Checkmk API access, which until now was covered by the management VLAN:

    ```
    [IPSET management]
    10.10.0.0/24
    10.15.0.10
    10.15.0.11

    [RULES]
    IN ACCEPT -source +checkmk -p tcp -dport 8006    # add to the existing rules: special agent (API token, PVEAuditor)
    ```

    Test the whole of step 7 through the jump hosts.
2. **Remove the VLAN** and keep only the nodes, PBS and the jump hosts. The nodes must stay in the set because they reach each other's web UI and SSH on the management network:

    ```
    [IPSET management]
    10.10.0.11
    10.10.0.12
    10.10.0.13
    10.10.0.21
    10.15.0.10
    10.15.0.11
    ```

    Proxmox also adds the local cluster network to this set by itself (alias `cluster_network`). `pve-firewall compile | grep -A3 management` shows the result; `pve-firewall status` must report `running`.
3. **PBS:** the PBS firewall (Proxmox guide, step 10) allows 8007 from the backup network (backups from the PVE nodes) and, for the web UI and SSH, only from `10.15.0.10` and `10.15.0.11` instead of the management VLAN.
4. **Check** from an admin workstation: `curl -k --max-time 5 https://pve1.intern.example.de:8006` must time out; through the tunnel (step 7) the login page must load.

## Step 7: Using the jump host from the admin workstation

The admin workstations are the enrolled Linux workstations from the FreeIPA guide, step 8. Two things are set up there once: an SSH client configuration and a Firefox proxy setting for the management names.

1. **SSH client** `/etc/ssh/ssh_config.d/20-jump.conf` (system-wide, distributed with the workstation build). The first matching value wins, so the jump host block comes before the general block:

    ```
    # Never hand the Kerberos ticket or the agent to the jump hosts.
    Host jump1.intern.example.de jump2.intern.example.de
        GSSAPIAuthentication yes
        GSSAPIDelegateCredentials no
        ForwardAgent no
        ExitOnForwardFailure yes
        ServerAliveInterval 15

    # Proxmox nodes, PBS and (phase 2) all servers through the jump host.
    Host pve?.intern.example.de pbs?.intern.example.de
        ProxyJump jump1.intern.example.de,jump2.intern.example.de
    ```

    `ProxyJump` with two hosts would chain them; to use `jump2` as a fallback instead, use `ProxyJump jump1.intern.example.de` here and `ssh -J jump2.intern.example.de pve1.intern.example.de` when `jump1` is down. With `ProxyJump`, the SSH session to `pve1` is end-to-end: the workstation authenticates to `pve1` directly, and the ticket forwarding configured in the FreeIPA guide happens only towards the target, never to the jump host.
2. **Tunnel for the web UIs.** A SOCKS tunnel keeps the real host names in the browser, so TLS certificates and WebAuthn work unchanged:

    ```
    ssh -N -D 127.0.0.1:1080 jump1.intern.example.de
    ```

    Wrap it in a small script or a systemd user unit (`pve-tunnel.service`) that admins start when needed. Bind only to `127.0.0.1`.
3. **Firefox** sends only the management names through the tunnel, and resolves them through it. `/etc/firefox/pve.pac`:

    ```js
    function FindProxyForURL(url, host) {
      if (/^(pve[0-9]+|pbs[0-9]+)\.intern\.example\.de$/.test(host)) {
        return "SOCKS5 127.0.0.1:1080";
      }
      return "DIRECT";
    }
    ```

    Add to the existing `/etc/firefox/policies/policies.json` (which already holds `Authentication.SPNEGO` and `Certificates.Install` from the FreeIPA guide):

    ```json
    "Proxy": {
      "Mode": "autoConfig",
      "AutoConfigURL": "file:///etc/firefox/pve.pac",
      "UseProxyForDNS": true,
      "Locked": true
    }
    ```

    `UseProxyForDNS` matters twice: the jump host resolves the name, so `PermitOpen` sees `pve1.intern.example.de`, and the workstation does not need to resolve management names at all.
4. **Log in** at `https://pve1.intern.example.de:8006` with the Proxmox account (`mmuster-pve@ipa`), password and FIDO2 key, as before. The noVNC and xterm.js consoles run over the same 8006 connection and work through the tunnel; SPICE (3128) is not offered.

## Step 8: Logging, audit and session evidence

The audit question is "who did what on which management system, when, from where". Three sources answer it together on the log server:

| Question | Source |
| --- | --- |
| Who logged in to the jump host, with which principal or key, from which workstation | sshd at `VERBOSE` (`Accepted gssapi-with-mic for mmuster from 10.12.0.50`, `Authorized to mmuster`) |
| Which target did that person open, when | nftables `jump-fwd:` lines with `UID=` |
| What was done in Proxmox | Proxmox task log and `/var/log/pveproxy/access.log` per user (`mmuster-pve@ipa`), forwarded by the nodes (Proxmox guide, step 11) |
| What a jump host admin did on the jump host | auditd (`execve`, TTY input) |

1. **Forward everything** to the log server as in the Ubuntu guide, step 4.11 (journald persistent, rsyslog `*.* @@log.intern.example.de:514`). Keep 90 days online, one year archived, or what your policy requires.
2. **auditd.** Use the rules from the Ubuntu guide, step 4.9, without the container lines, and add the jump-specific files and the commands of shell users. `/etc/audit/rules.d/50-hardening.rules`, before the final `-e 2`:

    ```
    -w /etc/ssh/sshd_config.d/ -p wa -k sshd
    -w /etc/krb5.keytab -p rwa -k keytab
    -w /etc/sssd/ -p wa -k sssd
    -w /etc/nftables.conf -p wa -k firewall
    -w /etc/pam.d/ -p wa -k pam
    -a always,exit -F arch=b64 -S execve -F auid>=1000 -F auid!=unset -k user-exec
    -a always,exit -F arch=b32 -S execve -F auid>=1000 -F auid!=unset -k user-exec
    -a always,exit -F arch=b64 -S connect -F auid>=1000 -F auid!=unset -F success=0 -k denied-connect
    ```

    Only `jump-admins` have a shell, so `user-exec` stays small. On a jump host every command by a person is worth recording.
3. **TTY input of shell sessions.** Add `session required pam_tty_audit.so enable=* log_passwd=0` to `/etc/pam.d/sshd`; `aureport --tty` shows what `jump-admins` typed. If your mirror carries `tlog`, SSSD session recording (`[session_recording] scope = some`, `groups = jump-admins`) gives replayable recordings instead.
4. **Alerts** on the log server or in Checkmk:
    - `nft-out-drop:` from a jump host: someone tried a target that is not allowed.
    - sshd `Failed`/`Invalid user` bursts, and any login of the local `breakglass` account.
    - A login to a jump host by a user who is not in `jump-users`/`jump-admins` (should be impossible; means HBAC or `AllowGroups` changed).
    - Changes under the audit keys `sshd`, `firewall`, `keytab`, `pam`.
    - Direct access to 8006/8007 from any source other than the jump hosts and Checkmk in the Proxmox firewall log.
5. **AIDE** over the whole system (no exclusions apart from `/run`), daily timer, as in the Ubuntu guide step 4.10.

## Step 9: OpenSCAP scan and tailoring

Scan and remediate as in the Ubuntu guide, step 5, before the host goes into service. The jump host has its own tailoring role, because its deviations differ from the application servers:

- role [`tailoring/roles/jumphost.yaml`](../tailoring/roles/jumphost.yaml): nftables instead of ufw/iptables, journald forwarding to rsyslog, GSSAPI for SSH, **SSH forwarding** (`sshd_disable_forwarding`), `LogLevel VERBOSE` (`sshd_set_loglevel_info`)
- host [`tailoring/hosts/jump1.yaml`](../tailoring/hosts/jump1.yaml): no host-only deviations

The list is provisional until the first scan with 26.04 content, like the `ubuntu-app` role. Build and install the tailoring file as described in [`tailoring/README.md`](../tailoring/README.md), step 5, and set in `/etc/scap/scan.conf`:

```
TAILORING="/etc/scap/tailoring.xml"
TAILORED_PROFILE="xccdf_org.ssgproject.content_profile_jumphost_cis_l2"
```

Use `jump2` as the `testing` host for SCAP content and tailoring releases, `jump1` as `production`.

## Step 10: Acceptance

| Test | Expected |
| --- | --- |
| `ssh jump1.intern.example.de` as a `jump-users` member after passkey login | authenticated, then "This account is currently not available" |
| same as a `jump-admins` member | shell; `sudo -l` works with the passkey ticket |
| `ssh jump1…` with a password-issued ticket (`kinit admin`) | `Permission denied` (KDC refuses the service ticket) |
| `ssh jump1…` with a plain `ed25519` key | `Permission denied` |
| `ssh jump1…` as a FreeIPA user outside both groups | `Permission denied` (HBAC) |
| `ssh pve1.intern.example.de` from a workstation | works through `jump1`; on `jump1` no ticket for the user (`ls /tmp/krb5cc_*` shows none) |
| `ssh -L 9000:apps1.intern.example.de:443 jump1…` | `open failed: administratively prohibited` |
| `ssh -R 9000:localhost:22 jump1…` | `remote port forwarding failed` |
| `ssh -W 10.10.0.11:8006 jump1…` (IP instead of name) | refused |
| Proxmox UI at `https://pve1.intern.example.de:8006` through the SOCKS tunnel, login with FIDO2 key | works; noVNC console of a VM opens |
| `curl -k https://pve1.intern.example.de:8006` from a workstation without tunnel | times out |
| `jump-fwd:` line on the log server for that access | present, `UID=` matches the user |
| `ss -tlnp` on the jump host | only `sshd` on `10.15.0.10:22` and the Checkmk agent |
| Shut down `jump1` | access through `jump2` works |
| Both jump hosts down | break-glass path through the BMC console works (step 12) |
| `qm terminal 150` on the node | login prompt of the jump host; `breakglass` can log in, `jump-users` cannot |
| OpenSCAP scan with the tailoring file | no failures except entries in `accepted-fails.txt` |

## Step 11: Operations

- **Updates** with the [`update-ubuntu/`](../update-ubuntu/README.md) tooling: `jump2` from the `testing` channel first, `jump1` a few days later from `production`. Reboot one host at a time and announce it, because open tunnels break.
- **Access reviews** quarterly: members of `jump-users` and `jump-admins`, the HBAC rule, FIDO2 SSH keys stored in FreeIPA (`ipa user-find --all | grep -i 'ssh public key'`), the `PermitOpen` list and the nftables targets.
- **Leaver or lost key:** `ipa user-disable <user>` (or remove the passkey and SSH key), then end open connections on both jump hosts: `loginctl terminate-user <user>` or `pkill -KILL -u <user>`. Existing tickets otherwise remain usable for SSH to targets until they expire.
- **New target** (e.g. another Proxmox node): change `PermitOpen` (step 5) and the nftables target set (step 6) in the same change, and the PAC file pattern if the name does not match. Review both in one pull request of your configuration management.
- **Rebuild instead of repair.** On any suspicion of compromise, take the host off the network (Proxmox: disconnect the NIC), keep the disk for forensics, and rebuild from autoinstall. The second jump host keeps admins working. Also rotate the host keytab (`ipa-getkeytab`) and the SSH host keys; publish the new host keys through FreeIPA (`ipa-client-install` does this) so workstations do not learn them by trust on first use.
- **Yearly:** break-glass test (step 12), review of this design against the current CIS benchmark and OpenSSH release notes.

## Step 12: Emergency access (break-glass)

Emergency access answers one question: how do authorised admins get in when the normal path is broken, without weakening the normal path the rest of the time. The established practice (for example NIST SP 800-53 Rev. 5, AC-2(2) "Automated Temporary and Emergency Account Management", and the account and firewall advice in the Proxmox documentation) comes down to five rules:

1. **Independent of what can fail.** The emergency path must not need FreeIPA, DNS, the jump hosts, the VM network or the cluster itself. It uses local accounts and the out-of-band (BMC) network.
2. **Few, strong, sealed credentials.** Unique per device, long random passwords, never used day to day, stored sealed.
3. **Two people and a ticket.** Opening the seal needs two people and an incident or change ticket; every use is logged.
4. **Rotate after every use.** Anything that was unsealed is changed and resealed afterwards.
5. **Tested regularly.** An untested emergency path is assumed broken: test it at least yearly and after every change to firewall, BMC or accounts.

### What fails, and the way in

| Situation | Way in | Credentials needed |
| --- | --- | --- |
| One jump host down | the other jump host (`ssh -J jump2…`) | normal |
| Both jump hosts down, cluster running | BMC console of a node → node shell → `qm start 150` / `qm terminal 150` (serial console of the jump host) | BMC account, node `root` password, jump host `breakglass` password |
| Jump host misconfigured (sshd, nftables) | serial console from the node: `qm terminal 150`, log in as `breakglass`, fix, `sshd -t` | as above |
| Proxmox firewall locks out the jump hosts | BMC console of a node → `pve-firewall stop` (with the nftables backend `systemctl stop proxmox-firewall`), fix `/etc/pve/firewall/cluster.fw`, `pve-firewall start` | BMC account, node `root` password |
| FreeIPA down (LDAP logins to Proxmox fail) | jump host as usual (the unattended build has no FreeIPA dependency) → Proxmox UI as `root@pam` with password and WebAuthn | `root@pam` password, FIDO2 key or TFA recovery key |
| An admin's FIDO2 keys lost | spare key; otherwise a `jump-admin` replaces the key file; in Proxmox the user's TFA recovery key, or an administrator removes or unlocks the factor (`pveum user tfa unlock <user>`) | another admin |
| Cluster down | BMC consoles of the nodes; node shells as `root` | BMC account, node `root` password |
| BMC network down too | physical console at the rack | node `root` password, physical access |

The node `root` password at the console is plain Linux PAM: Proxmox two-factor authentication protects the web UI and API, not the text console. That is why the node `root` passwords are the most valuable items in the kit.

### The break-glass kit

| Item | Where | Rotation |
| --- | --- | --- |
| BMC account per node, unique password (Proxmox guide, step 1) | sealed envelope | after use, at least yearly |
| `root` password per Proxmox node and PBS, unique (Proxmox guide, step 4) | sealed envelope | after use |
| `root@pam` second factor: a dedicated FIDO2 key plus the printed TFA recovery keys (Proxmox: one set of single-use keys per user) | sealed envelope / safe | recovery keys after use (generate a new set) |
| `breakglass` password per jump host | sealed envelope | after use |
| PBS encryption key (Proxmox guide, step 10) | already sealed | – |
| Break-glass workstation: a hardened laptop used for nothing else, stored switched off in the safe, with the BMC CA certificates and this runbook | safe | patched at each test |
| Network plan: which switch port is the out-of-band network, BMC IPs | printed, in the kit | after changes |

Keep two identical kits in two separate safes (fire, access). Use numbered tamper-evident envelopes and record the numbers in the ticket system, so a broken seal is noticed at the next check.

Generate the passwords with a random generator on an offline machine, at least 20 characters, for example `openssl rand -base64 24`, and print them; do not store them in a password manager that itself depends on the infrastructure being recovered.

### Set up

1. **Out-of-band network:** separate switch or VLAN for the BMCs, not routed to any other network; the only device that is ever plugged in is the break-glass workstation (and, if used, a monitoring probe with read-only BMC accounts).
2. **BMC accounts:** one administrative account per BMC, default accounts disabled or renamed, password changed, firmware current, unused services (IPMI over LAN, if not needed; SNMP) off, BMC audit log enabled.
3. **Node `root`:** unique password per node, SSH root login only with keys between the cluster nodes (Proxmox guide), console login with the password.
4. **`root@pam` in Proxmox:** WebAuthn with a dedicated key, plus a set of TFA recovery keys printed into the kit.
5. **Jump hosts:** `breakglass` account (created by the unattended installation, password from the sealed envelope), serial console enabled (`--serial0 socket`, step 2), not allowed over SSH.
6. **Alerting:** every BMC login, every login as node `root` at the console, every `root@pam` web login and every `breakglass` login raises an alert on the log server or in Checkmk (step 8).

### Runbook

1. Open an incident ticket. Two people are present for the whole session.
2. Break the seal, record envelope number, time and names in the ticket.
3. Connect the break-glass workstation to the out-of-band network, open the BMC console of a node, log in as `root`.
4. Do the minimum needed to restore the normal path (start or repair the jump host, stop or fix the Proxmox firewall, …). Note every command in the ticket.
5. Test the normal path again through a jump host.
6. Disconnect the workstation, return it to the safe.
7. **Rotate** everything that was unsealed: BMC password, node `root` password (`passwd` on that node), `breakglass` password (`passwd breakglass` on the jump host; the hash in the build config is then outdated, rebuild seeds from the new hash), Proxmox recovery keys. Print and seal new envelopes.
8. Review the logs of the session (BMC audit log, node `auth.log`/journal, Proxmox task log, jump host audit log) and close the ticket with a short report.

### Yearly test

Run the runbook against `jump2` and one node in a maintenance window: shut down both jump hosts, enter via BMC, start `jump2` from the node shell, log in on its serial console as `breakglass`, and log in to the Proxmox UI as `root@pam` once with a recovery key. Then rotate as in step 7 of the runbook and record the result.

## Alternatives not chosen

**Apache Guacamole (option B).** Choose it only if admin workstations cannot run SSH and Firefox with a proxy, for example unmanaged Windows clients, or if full video recording of web sessions is a hard requirement. Then:

- Guacamole runs on its own hardened VM (same base as here), not on the jump host, with TLS from the FreeIPA CA, the database local and not reachable, and login via OpenID Connect or header authentication from FreeIPA with TOTP or a FIDO2 key on the Guacamole login.
- The browser for the Proxmox UI runs on a separate hardened desktop VM behind Guacamole. Proxmox WebAuthn does not work there, because the key is not present on that desktop: you would have to switch the Proxmox accounts to TOTP, which is weaker. That is the main reason this guide does not recommend it.
- Enable session recording (`recording-path`), forward the recordings to protected storage, and restrict clipboard and file transfer.

**Browser on the jump host (option C).** Puts a browser, a GUI stack and session cookies on the most exposed host, and the FIDO2 key would have to be forwarded by USB. Not recommended.

**SSH certificates instead of Kerberos.** FreeIPA does not issue OpenSSH user certificates. A separate SSH CA with short-lived certificates is a good design, but it adds a system that the Kerberos and passkey setup already covers here.

## Deliberate deviations and open items

| CIS control (paraphrased) | Reason | Compensation |
| --- | --- | --- |
| Disable SSH forwarding (`DisableForwarding yes`) | The jump host exists to relay connections | Only local forwarding, fixed `PermitOpen` list, outbound nftables to the same targets with logging, no agent/X11/stream/remote forwarding |
| Disable GSSAPI authentication for SSH | Kerberos single sign-on with passkey-issued tickets | Authentication indicator `passkey` enforced by the KDC on the host principal; tickets max. 10 h |
| SSH `LogLevel INFO` | `VERBOSE` records key fingerprints and principals for the audit trail | CIS accepts `VERBOSE`; logs go to the central log server |
| Use ufw as host firewall | One firewall framework (nftables), as on the other Ubuntu hosts | nftables with default drop inbound and outbound |
| journald must not forward to syslog | rsyslog sends all logs to the central log server | `journald_forward_to_syslog` and rsyslog rules stay selected |

**To verify during the first build**

- [ ] Exact SSG rule IDs in the first 26.04 content with a CIS profile, and whether `sshd_disable_forwarding` is satisfied by `AllowTcpForwarding local` or expects `DisableForwarding yes` (tailoring role).
- [ ] `--auth-ind=passkey` on host principals: that SSSD on the jump host and `ipa-client-install` (host keytab, certmonger) are unaffected, and that `sudo` with `pam_sss_gss` still works for `jump-admins`.
- [ ] OpenSSH version on 26.04 supports `ChannelTimeout`, `UnusedConnectionTimeout` and `ForceCommand none` in a `Match` block as configured (`sshd -T`).
- [ ] Firefox: `UseProxyForDNS` is honoured for SOCKS5 proxies returned by the PAC file.
- [ ] nftables `log flags skuid` shows the user's UID for connections opened by sshd after privilege separation.
- [ ] The unattended installation on the real 26.04 ISO: whether the installer asks for confirmation before it runs the autoinstall, and `setup-in-target.sh` end to end ([`jumphost/README.md`](../jumphost/README.md#tested)).
- [ ] Whether `tlog` is available in the internal mirror for replayable session recording.
- [ ] Proxmox firewall: the management IP set without the whole VLAN still covers every node-to-node path the cluster needs (cluster tasks over SSH, console proxying).

## Sources

- [OpenSSH: sshd_config(5)](https://man.openbsd.org/sshd_config) – `PermitOpen`, `AllowTcpForwarding`, `ChannelTimeout`, `PubkeyAuthOptions`
- [OpenSSH: ssh_config(5)](https://man.openbsd.org/ssh_config) – `ProxyJump`, `GSSAPIDelegateCredentials`
- [OpenSSH: ssh-keygen(1), FIDO authenticator keys](https://man.openbsd.org/ssh-keygen)
- [Proxmox VE documentation: Firewall, IP sets and the management set](https://pve.proxmox.com/wiki/Firewall)
- [Proxmox VE documentation: User management and two-factor authentication](https://pve.proxmox.com/wiki/User_Management)
- [FreeIPA documentation](https://freeipa.readthedocs.io/) – Kerberos authentication indicators, passkey authentication
- [Mozilla: Firefox enterprise policy templates (Proxy)](https://mozilla.github.io/policy-templates/)
- [nftables wiki: Logging traffic](https://wiki.nftables.org/wiki-nftables/index.php/Logging_traffic)
- [Ubuntu installer: autoinstall reference](https://canonical-subiquity.readthedocs-hosted.com/en/latest/reference/autoinstall-reference.html) and [providing the autoinstall configuration](https://canonical-subiquity.readthedocs-hosted.com/en/latest/tutorial/providing-autoinstall.html)
- [Proxmox VE admin guide: Firewall (management IP set, `pve-firewall`)](https://pve.proxmox.com/pve-docs/chapter-pve-firewall.html)
- [Proxmox VE admin guide: User management (`root@pam`, TFA recovery keys, `pveum user tfa unlock`)](https://pve.proxmox.com/pve-docs/chapter-pveum.html)
- [NIST SP 800-53 Rev. 5](https://doi.org/10.6028/NIST.SP.800-53r5), AC-2(2) Automated Temporary and Emergency Account Management
- [Apache Guacamole manual](https://guacamole.apache.org/doc/gug/)
- [CIS Ubuntu Linux Benchmarks](https://www.cisecurity.org/benchmark/ubuntu_linux)
