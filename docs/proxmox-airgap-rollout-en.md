# Rolling out Proxmox VE in an air-gapped network

As of: 2026-11-29 · Generated from [`prompts/generate-proxmox-airgap-guide.md`](../prompts/generate-proxmox-airgap-guide.md) · Companion guide: [FreeIPA rollout](freeipa-airgap-rollout-en.md)

This guide builds a three-node Proxmox VE 9.2 cluster with Ceph as primary storage, an iSCSI SAN (multipath) as second VM tier, and a Proxmox Backup Server whose datastore sits on the same SAN, plus an offline backup copy. All packages come from an internal mirror fed through the air gap; users come from FreeIPA.

## Decisions taken

| Topic | Decision | Day-to-day consequence |
| --- | --- | --- |
| Primary storage | Ceph hyperconverged on all three nodes | Shared storage for live migration and HA; needs a dedicated 25 GbE storage network and ≥ 4 data disks per node |
| Second VM tier | iSCSI SAN, two paths with dm-multipath, shared LVM (thick) | Large or bulk VMs; no thin provisioning and no storage snapshots on this tier (see step 7) |
| Backup storage | PBS datastore on a SAN LUN (multipath) | Backups share the SAN with the second VM tier, so an offline copy is mandatory |
| Boot disks | ZFS RAID1 on two mirrored SSDs | One boot disk may fail without downtime |
| Repository | Proxmox no-subscription, mirrored with proxmox-offline-mirror | No vendor support; packages are less tested, so every snapshot goes to one node first ("testing") |
| Host hardening | Proxmox defaults plus targeted hardening (SSH, firewall, access, logging) | No CIS mapping; accepted risks are listed at the end |
| Host disk encryption | None | Unattended reboots; data at rest relies on physical security and encrypted backups |
| Secure Boot | Enabled on all nodes and PBS | Only signed kernels boot; third-party kernel modules need signing |
| Authentication | LDAP realm against FreeIPA, WebAuthn for every human account, `root@pam` sealed | FreeIPA outage blocks LDAP logins but not running guests |
| Web UI / API | Port 8006 only from the management VLAN | Admins work from the management VLAN or through a jump host ([jump host guide](jumphost-airgap-en.md), which narrows 8006 to the jump hosts) |
| Backup encryption | Client-side encryption on PVE, key printed and sealed | A lost key means unrecoverable backups |

Example values used throughout:

| Item | Value |
| --- | --- |
| Nodes | `pve1`, `pve2`, `pve3` (`.intern.example.de`), PBS `pbs1` |
| Management VLAN (admin access, node IPs) | `10.10.0.0/24` – `pve1` .11, `pve2` .12, `pve3` .13, `pbs1` .21 |
| Corosync link0 / link1 | `10.30.0.0/24` / `10.31.0.0/24` (same host part as management) |
| Ceph public / Ceph cluster | `10.40.0.0/24` / `10.41.0.0/24` |
| Migration | `10.42.0.0/24` |
| iSCSI path A / path B | `10.60.0.0/24` / `10.61.0.0/24` (SAN portals `.250` in each) |
| Backup network | `10.50.0.0/24` |
| Internal mirror | `repo.intern.example.de` |
| FreeIPA | `ipa1`–`ipa3.ipa.intern.example.de` = `10.20.0.11`–`.13` (as in the FreeIPA guide) |

## Step 1: Planning

Node names and corosync IPs cannot be changed safely after a node joins the cluster, so fix them first and record them in FreeIPA DNS and in every node's `/etc/hosts`.

1. **Hardware per node:** 2 CPU sockets or one high-core CPU, RAM for guests plus ~8 GB per Ceph OSD plus 8 GB for the host, two SSDs for boot (ZFS RAID1), at least four enterprise NVMe/SSDs with power-loss protection for Ceph, two 25 GbE ports (bond for Ceph/migration), two dedicated 1/10 GbE ports for corosync, two ports for iSCSI (one per path), management/VM ports, and an out-of-band controller (IPMI/iDRAC/iLO).
2. **Naming and DNS:** A records for `pve1–3` and `pbs1` on the management IPs in FreeIPA DNS, PTR records in the reverse zone. The cluster itself must not depend on DNS: put all node names into `/etc/hosts` on every node.
3. **Time:** both internal NTP sources on every node and on PBS. Ceph warns at clock skew above 0.05 s.
4. **Out-of-band management:** own network, not routed to VM networks, unique BMC passwords sealed, BMC firmware current.
5. **FreeIPA dependency:** FreeIPA runs as VMs on this cluster. Proxmox must start, form quorum and run guests without FreeIPA; only LDAP logins and certificate renewals depend on it.

**Networks**

| Network | Subnet / VLAN | Purpose | Physical |
| --- | --- | --- | --- |
| Management | `10.10.0.0/24` | Node IPs, web UI/API, SSH, LDAP/DNS/NTP to FreeIPA, monitoring | bond0 (2 × 10 GbE), VLAN 10 |
| Corosync link0 | `10.30.0.0/24` | Cluster communication, low latency | dedicated NIC eno3, no bond |
| Corosync link1 | `10.31.0.0/24` | Redundant cluster communication | dedicated NIC eno4, separate switch |
| Ceph public | `10.40.0.0/24` | Client ↔ monitor/OSD traffic | bond1 (2 × 25 GbE, LACP), VLAN 40 |
| Ceph cluster | `10.41.0.0/24` | OSD replication | bond1, VLAN 41 |
| Migration | `10.42.0.0/24` | Live migration | bond1, VLAN 42 |
| iSCSI path A / B | `10.60.0.0/24` / `10.61.0.0/24` | SAN, one subnet per path, no bond | ens1f0 / ens1f1 to separate switches |
| Backup | `10.50.0.0/24` | PVE → PBS traffic | bond0, VLAN 50 |
| VM networks | VLANs 100–199 | Guest traffic | bond0, VLAN-aware bridge `vmbr0` |
| Out-of-band | separate | BMC access | BMC port |

**Ports**

| Port | Protocol | From | Purpose |
| --- | --- | --- | --- |
| 8006 | TCP | management VLAN, other nodes | Web UI, API, noVNC/xterm.js console |
| 22 | TCP | management VLAN, other nodes | SSH (admins, migration tunnels, cluster tasks) |
| 3128 | TCP | management VLAN | SPICE proxy (only if SPICE is used) |
| 5405–5412 | UDP | corosync networks | Corosync |
| 5900–5999 | TCP | other nodes | VNC websocket between nodes |
| 60000–60050 | TCP | migration network | Live migration (insecure mode only; secure mode tunnels via SSH) |
| 3300, 6789 | TCP | Ceph public | Ceph monitors |
| 6800–7568 | TCP | Ceph public/cluster | Ceph OSDs, managers |
| 3260 | TCP | nodes, PBS → SAN | iSCSI |
| 8007 | TCP | nodes (backup network), management VLAN | PBS API and backups |
| 80 | TCP | FreeIPA servers | ACME http-01 validation (step 8) |
| 6556 | TCP | Checkmk server | Checkmk agent |

## Step 2: Internal package mirror

Every package reaches the nodes through proxmox-offline-mirror (POM): mirror outside, export to a medium, serve inside as dated snapshots. No subscription is needed for offline mirroring of APT repositories; offline subscription keys are not needed for the no-subscription repository.

**Repositories to mirror (Debian 13 "Trixie" base)**

| Mirror ID | Repository line |
| --- | --- |
| `debian-trixie` | `deb http://deb.debian.org/debian trixie main contrib non-free-firmware` |
| `debian-trixie-updates` | `deb http://deb.debian.org/debian trixie-updates main contrib non-free-firmware` |
| `debian-trixie-security` | `deb http://security.debian.org/debian-security trixie-security main contrib non-free-firmware` |
| `pve-trixie-no-subscription` | `deb http://download.proxmox.com/debian/pve trixie pve-no-subscription` |
| `pbs-trixie-no-subscription` | `deb http://download.proxmox.com/debian/pbs trixie pbs-no-subscription` |
| `ceph-tentacle-trixie` | `deb http://download.proxmox.com/debian/ceph-tentacle trixie no-subscription` |

Proxmox VE 9.2 is built on Debian 13.5 "Trixie" and ships with Linux kernel 7.0, and Ceph Tentacle 20.2.1 is the new default stable release, with Ceph Squid 19.2.3 still available as an option.

1. **Outside (internet side):** a small Debian 13 VM with `proxmox-offline-mirror`. Run the wizard `proxmox-offline-mirror setup` once per mirror; it writes `/etc/proxmox-offline-mirror.cfg` with entries like:

    ```
    mirror: pve-trixie-no-subscription
        architectures amd64
        base-dir /var/lib/proxmox-offline-mirror/mirrors/
        ignore-errors false
        key-path /usr/share/keyrings/proxmox-archive-keyring.gpg
        repository deb http://download.proxmox.com/debian/pve trixie pve-no-subscription
        sync true
        verify true
    ```

    POM checks the repository signatures against `key-path` on every snapshot. Use the Debian archive keyring for the Debian mirrors.
2. **Create snapshots** of all mirrors, then a medium (USB disk) and sync it:

    ```
    for m in debian-trixie debian-trixie-updates debian-trixie-security \
             pve-trixie-no-subscription pbs-trixie-no-subscription ceph-tentacle-trixie; do
        proxmox-offline-mirror mirror snapshot create "$m"
    done

    proxmox-offline-mirror config media add --id airgap \
      --mirrors debian-trixie --mirrors debian-trixie-updates --mirrors debian-trixie-security \
      --mirrors pve-trixie-no-subscription --mirrors pbs-trixie-no-subscription \
      --mirrors ceph-tentacle-trixie \
      --sync true --verify-mode size --mountpoint /mnt/medium
    proxmox-offline-mirror medium sync airgap
    proxmox-offline-mirror mirror gc        # free space of unreferenced files
    ```
3. **Transfer** the medium through your transfer process (malware scan, logging, four-eyes).
4. **Inside:** copy the medium's mirror directories to the internal mirror web server under `/srv/www/repo/`, keep dated snapshot directories, and point two symlinks per mirror at a snapshot: `testing` and `production`. [`update-proxmox/10-mirror-snapshot.sh`](../update-proxmox/10-mirror-snapshot.sh) in this repo does this and verifies signatures and hashes first. Serve read-only via nginx on `http://repo.intern.example.de/`.
5. **APT sources on the nodes** (deb822). The channel is selected by one path element; `apt` checks signatures again with the keyrings already installed on Proxmox:

    `/etc/apt/sources.list.d/debian.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie
    Suites: trixie
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie-updates
    Suites: trixie-updates
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

    Types: deb
    URIs: http://repo.intern.example.de/production/debian-trixie-security
    Suites: trixie-security
    Components: main contrib non-free-firmware
    Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
    ```

    `/etc/apt/sources.list.d/proxmox.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/pve-trixie-no-subscription
    Suites: trixie
    Components: pve-no-subscription
    Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
    ```

    `/etc/apt/sources.list.d/ceph.sources`

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/ceph-tentacle-trixie
    Suites: trixie
    Components: no-subscription
    Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
    ```

    Remove or disable `pve-enterprise.sources` and `ceph.sources` entries pointing to `enterprise.proxmox.com`. The exact directory layout under each mirror depends on how you copy the medium; check that `http://repo.intern.example.de/production/pve-trixie-no-subscription/dists/trixie/Release` exists.

## Step 3: Install the nodes

Nodes are installed unattended from a prepared ISO, so all three are identical and a broken node can be rebuilt in minutes.

1. **Verify the ISO** outside before it crosses the air gap: compare the SHA256 sum with the value on the Proxmox download page.
2. **UEFI settings** on each server: UEFI mode, Secure Boot on, virtualization (VT-x/AMD-V) and IOMMU (VT-d/AMD-Vi) on, unused onboard devices off, boot order disk → USB only for installation, firmware/BIOS password set and sealed, BMC password changed.
3. **Answer file** per node, e.g. `answer-pve1.toml`. Generate the password hash with `openssl passwd -6` and keep the clear-text password sealed:

    ```
    [global]
    keyboard = "de"
    country = "de"
    fqdn = "pve1.intern.example.de"
    mailto = "pve-alerts@intern.example.de"
    timezone = "Europe/Berlin"
    root-password-hashed = "<hash from openssl passwd -6>"
    root-ssh-keys = ["sk-ssh-ed25519@openssh.com AAAA... admin1-yubikey"]

    [network]
    source = "from-answer"
    cidr = "10.10.0.11/24"
    dns = "10.20.0.11"
    gateway = "10.10.0.1"
    filter.ID_NET_NAME_MAC = "*<last 6 hex digits of the management NIC MAC>"

    [disk-setup]
    filesystem = "zfs"
    zfs.raid = "raid1"
    disk-list = ["sda", "sdb"]
    ```

    `dns` points at an IPA server; `/etc/hosts` (step 4) keeps the cluster independent of it.
4. **Prepare and validate the ISO** (on an admin workstation inside, with `proxmox-auto-install-assistant` and `xorriso` from the internal mirror):

    ```
    proxmox-auto-install-assistant validate-answer answer-pve1.toml
    proxmox-auto-install-assistant prepare-iso proxmox-ve_9.2-1.iso \
      --fetch-from iso --answer-file answer-pve1.toml
    ```

    With `--fetch-from partition` one ISO serves all nodes and each USB stick carries its own `answer.toml` on a partition labelled `PROXMOX-AIS`.
5. **Boot and check:** after installation `pveversion -v`, `mokutil --sb-state` (shows SecureBoot enabled), `zpool status rpool` (both disks ONLINE), `ip -br a`.

## Step 4: Harden each node

Each node keeps the Proxmox defaults and gets targeted hardening of the parts attackers use: package sources, SSH, services, logging and time.

> Optional: an informational OpenSCAP scan (Debian `standard` profile, Debian OVAL feed) per node – see the [OpenSCAP tutorial](openscap-airgap-tutorial-en.md). The Debian feed does not cover Proxmox's own packages. Deviations (root SSH between nodes, chrony instead of ntp) are in [`tailoring/roles/proxmox-ve.yaml`](../tailoring/roles/proxmox-ve.yaml) and [`proxmox-backup.yaml`](../tailoring/roles/proxmox-backup.yaml).

1. **Internal repositories and update:** replace the sources with the files from step 2, then:

    ```
    rm -f /etc/apt/sources.list.d/pve-enterprise.sources
    apt update && apt full-upgrade
    ```

    Remove the "no valid subscription" pop-up only if your policy allows patching UI files; it does not affect function.
2. **Hosts file** on every node (identical):

    ```
    10.10.0.11 pve1.intern.example.de pve1
    10.10.0.12 pve2.intern.example.de pve2
    10.10.0.13 pve3.intern.example.de pve3
    10.10.0.21 pbs1.intern.example.de pbs1
    ```
3. **SSH.** Proxmox needs root SSH between nodes (migration, cluster tasks; keys in `/etc/pve/priv/authorized_keys`). So root logins stay, but only with keys and only from known networks. `/etc/ssh/sshd_config.d/10-hardening.conf`:

    ```
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    X11Forwarding no
    AllowTcpForwarding no
    MaxAuthTries 3
    LoginGraceTime 30

    Match Address 10.10.0.0/24,10.30.0.0/24,10.31.0.0/24,10.42.0.0/24
        PermitRootLogin prohibit-password
        AllowTcpForwarding yes
    ```

    Admins log in as root with personal FIDO2 SSH keys (`sk-ssh-ed25519`) whose comment names the person, from the management VLAN. Proxmox nodes are not enrolled as FreeIPA clients: this would make node access depend on VMs running on the same cluster.
4. **Unused services off:** `systemctl disable --now rpcbind.socket rpcbind.service` unless NFS storage is used; `postfix` stays but relays only to the internal SMTP relay (`relayhost = [smtp.intern.example.de]`, `inet_interfaces = loopback-only`).
5. **Time:** `/etc/chrony/sources.d/internal.sources`:

    ```
    server ntp1.intern.example.de iburst
    server ntp2.intern.example.de iburst
    ```

    Remove the Debian pool line from `/etc/chrony/chrony.conf`, then `systemctl restart chrony && chronyc sources`.
6. **Logging:** `apt install auditd rsyslog`; forward to the internal log server (`/etc/rsyslog.d/90-remote.conf`: `*.* @@log.intern.example.de:514`). Audit rules for changes to `/etc/pve`, `/etc/ssh`, `/etc/passwd`, and for `sudo`/`su`.
7. **Kernel and AppArmor:** leave AppArmor enabled (Proxmox ships profiles for LXC). Do not disable IP forwarding globally: bridges and SDN need it; the PVE firewall (step 6) filters instead.
8. **Root password and BMC:** root password from the answer file sealed, used only at the console or BMC; `root@pam` additionally gets WebAuthn in step 8.
9. **Check:** `ss -tulpn` shows only expected listeners (sshd, pveproxy 8006, spiceproxy 3128, corosync, chronyd, postfix on loopback, rpcbind gone). Optional: `apt install lynis && lynis audit system` and keep the report as baseline.

## Step 5: Create the cluster

The cluster runs corosync on two dedicated links, so losing one switch or NIC does not cost quorum.

1. On `pve1`:

    ```
    pvecm create pve-cluster --link0 10.30.0.11 --link1 10.31.0.11
    ```
2. On `pve2` and `pve3` (asks for `pve1`'s root password once, or use `--use_ssh`):

    ```
    pvecm add 10.10.0.11 --link0 10.30.0.12 --link1 10.31.0.12   # on pve2
    pvecm add 10.10.0.11 --link0 10.30.0.13 --link1 10.31.0.13   # on pve3
    ```
3. Verify:

    ```
    pvecm status            # Quorate: Yes, 3 nodes
    corosync-cfgtool -s     # both links connected on every node
    ```
4. **Rules:** never rename a node or change its corosync IPs after joining; never put migration or storage traffic on corosync links; a three-node cluster needs no QDevice. Add a QDevice only if the node count becomes even.
5. **Migration network** in `/etc/pve/datacenter.cfg`:

    ```
    migration: secure,network=10.42.0.0/24
    ```

## Step 6: Networking and firewall

Each node gets one VLAN-aware bridge for management, backup and guest VLANs, and dedicated interfaces for corosync, Ceph, migration and iSCSI; the PVE firewall drops everything not explicitly allowed.

1. **`/etc/network/interfaces` on `pve1`** (adjust names and host parts):

    ```
    auto lo
    iface lo inet loopback

    auto eno1
    iface eno1 inet manual
    auto eno2
    iface eno2 inet manual

    auto bond0
    iface bond0 inet manual
        bond-slaves eno1 eno2
        bond-mode 802.3ad
        bond-miimon 100
        bond-xmit-hash-policy layer3+4

    auto vmbr0
    iface vmbr0 inet manual
        bridge-ports bond0
        bridge-stp off
        bridge-fd 0
        bridge-vlan-aware yes
        bridge-vids 10 50 100-199

    auto vmbr0.10
    iface vmbr0.10 inet static
        address 10.10.0.11/24
        gateway 10.10.0.1

    auto vmbr0.50
    iface vmbr0.50 inet static
        address 10.50.0.11/24

    auto eno3
    iface eno3 inet static
        address 10.30.0.11/24
    auto eno4
    iface eno4 inet static
        address 10.31.0.11/24

    auto bond1
    iface bond1 inet manual
        bond-slaves ens2f0 ens2f1
        bond-mode 802.3ad
        bond-miimon 100
        bond-xmit-hash-policy layer3+4
        mtu 9000

    auto bond1.40
    iface bond1.40 inet static
        address 10.40.0.11/24
        mtu 9000
    auto bond1.41
    iface bond1.41 inet static
        address 10.41.0.11/24
        mtu 9000
    auto bond1.42
    iface bond1.42 inet static
        address 10.42.0.11/24
        mtu 9000

    auto ens1f0
    iface ens1f0 inet static
        address 10.60.0.11/24
        mtu 9000
    auto ens1f1
    iface ens1f1 inet static
        address 10.61.0.11/24
        mtu 9000
    ```

    MTU 9000 only if every switch port and the SAN use jumbo frames end to end; test with `ping -M do -s 8972 10.40.0.12`. Apply with `ifreload -a`.
2. **Firewall, datacenter level.** Keep a BMC console open before enabling: a wrong rule locks you out. `/etc/pve/firewall/cluster.fw`:

    ```
    [OPTIONS]
    enable: 1
    policy_in: DROP
    policy_out: ACCEPT

    [IPSET management]
    10.10.0.0/24

    [IPSET ipa]
    10.20.0.11
    10.20.0.12
    10.20.0.13

    [IPSET checkmk]
    10.10.0.60

    [RULES]
    IN ACCEPT -source +management -p tcp -dport 8006
    IN ACCEPT -source +management -p tcp -dport 22
    IN ACCEPT -source +management -p icmp
    IN ACCEPT -source 10.42.0.0/24 -p tcp -dport 22
    IN ACCEPT -source 10.42.0.0/24 -p tcp -dport 60000:60050
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 3300
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 6789
    IN ACCEPT -source 10.40.0.0/24 -p tcp -dport 6800:7568
    IN ACCEPT -source 10.41.0.0/24 -p tcp -dport 6800:7568
    IN ACCEPT -source +ipa -p tcp -dport 80
    IN ACCEPT -source +checkmk -p tcp -dport 6556
    ```

    The `management` IP set is special: Proxmox always allows web UI and SSH from it. Corosync traffic on the cluster links is allowed automatically while the firewall is on. Leave the iSCSI interfaces without inbound rules: the nodes only initiate connections to the SAN.
3. **Firewall, VM level:** enable the firewall on every VM NIC (`firewall=1`), default `policy_in: DROP` per VM, rules per VM or via security groups (`[group web]` in `cluster.fw`).
4. **Check from outside the management VLAN:** `curl -k https://10.10.0.11:8006` must time out; from inside it must answer.

## Step 7: Storage

Ceph carries the normal VM disks; the SAN carries large or bulk VMs as shared LVM; both are reachable from every node, so HA and live migration work on both tiers.

**Ceph**

1. Install Ceph packages from the internal mirror on every node. `pveceph install` writes its own `ceph.sources`; afterwards point it back to the internal mirror if it was changed, then run `apt update`:

    ```
    pveceph install --repository no-subscription --version tentacle
    cat /etc/apt/sources.list.d/ceph.sources     # must point to repo.intern.example.de
    ```
2. Initialise and create monitors, managers and OSDs:

    ```
    pveceph init --network 10.40.0.0/24 --cluster-network 10.41.0.0/24   # once, on pve1
    pveceph mon create                                                   # on every node
    pveceph mgr create                                                   # on every node
    pveceph osd create /dev/nvme1n1                                      # per data disk, per node
    ```
3. Pool and storage (size 3, min_size 2 are the defaults):

    ```
    pveceph pool create vm-ceph --add_storages
    ceph -s          # HEALTH_OK, 3 mons, 3 mgrs, all OSDs up/in
    ```
4. Rules: never set `min_size 1`; keep at least 20 % free raw capacity so a node failure can rebalance; set `noout` before planned reboots (step 13).

**iSCSI SAN with multipath (second VM tier)**

1. Packages and initiator name on every node:

    ```
    apt install open-iscsi multipath-tools
    cat /etc/iscsi/initiatorname.iscsi      # give each node's IQN to the SAN admin
    ```

    The SAN admin creates a host group with the three IQNs and maps the LUN `san-vm01` to it.
2. Discover and log in on both paths, start automatically at boot:

    ```
    iscsiadm -m discovery -t sendtargets -p 10.60.0.250
    iscsiadm -m discovery -t sendtargets -p 10.61.0.250
    iscsiadm -m node --op update -n node.startup -v automatic
    iscsiadm -m node --login
    ```
3. `/etc/multipath.conf` (take vendor-specific `devices` settings from the SAN vendor's Linux host guide):

    ```
    defaults {
        user_friendly_names yes
        find_multipaths     yes
        polling_interval    5
    }
    blacklist {
        devnode "^(rbd|nbd|zd)[0-9]*"
    }
    multipaths {
        multipath {
            wwid  <WWID of san-vm01 from /lib/udev/scsi_id -g -u -d /dev/sdX>
            alias san-vm01
        }
    }
    ```

    ```
    multipath -a <WWID>
    systemctl enable --now multipathd && multipath -r
    multipath -ll          # san-vm01 with 2 active paths
    ```
4. LVM on the multipath device (once, on one node) and shared storage for the cluster:

    ```
    pvcreate /dev/mapper/san-vm01
    vgcreate vg_san_vm /dev/mapper/san-vm01
    pvesm add lvm san-vm --vgname vg_san_vm --shared 1 --content images
    ```

    Run `multipath -ll` and `vgs` on `pve2` and `pve3`: both must show the device and the volume group.
5. **Limits of this tier:** shared LVM is thick-provisioned. Proxmox VE 9 can take snapshots on shared LVM as a volume chain, but the snapshot option for shared LVM is still experimental; do not enable it in production. Backups via PBS work without storage snapshots.

**ISO and templates:** a CephFS storage (`pveceph fs create --name cephfs --add-storage`) holds ISO images and container templates for all nodes. Build cloud-init VM templates from internal images only; never download images from inside the cluster.

## Step 8: Authentication and access

Humans sign in through FreeIPA with WebAuthn, automation uses API tokens, and `root@pam` is the sealed fallback for when FreeIPA is down.

1. **IPA CA on the nodes:** copy `/etc/ipa/ca.crt` from an IPA server to `/etc/pve/priv/ipa-ca.crt` (cluster-wide) and to `/usr/local/share/ca-certificates/ipa-ca.crt` on every node, then `update-ca-certificates`.
2. **FreeIPA side:** groups `proxmox-admins`, `proxmox-operators`, `proxmox-auditors` and a bind account `uid=proxmox,cn=sysaccounts,cn=etc,dc=ipa,dc=intern,dc=example,dc=de` (see the FreeIPA guide, step 12). Passkey-only admin accounts have no password and cannot use LDAP login; each admin gets a separate password account such as `mmuster-pve`, protected by WebAuthn in Proxmox.
3. **LDAP realm** (once, on any node):

    ```
    BASE=dc=ipa,dc=intern,dc=example,dc=de
    pveum realm add ipa --type ldap \
      --server1 ipa1.ipa.intern.example.de --server2 ipa2.ipa.intern.example.de \
      --port 636 --mode ldaps --verify 1 --capath /etc/pve/priv/ipa-ca.crt \
      --base_dn cn=users,cn=accounts,$BASE --user_attr uid \
      --bind_dn uid=proxmox,cn=sysaccounts,cn=etc,$BASE --password '<bind password>' \
      --filter "(|(memberOf=cn=proxmox-admins,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-operators,cn=groups,cn=accounts,$BASE)(memberOf=cn=proxmox-auditors,cn=groups,cn=accounts,$BASE))" \
      --group_dn cn=groups,cn=accounts,$BASE --group_name_attr cn \
      --group_filter '(|(cn=proxmox-admins)(cn=proxmox-operators)(cn=proxmox-auditors))' \
      --sync_attributes email=mail,firstname=givenName,lastname=sn \
      --sync-defaults-options 'scope=both,enable-new=1,remove-vanished=acl;entry;properties'
    ```

    Type the bind password interactively where possible (`pveum realm modify ipa --password` prompts) and clear the shell history line otherwise.
4. **Sync and ACLs.** Synced groups get the realm as suffix:

    ```
    pveum realm sync ipa --dry-run 1
    pveum realm sync ipa
    pveum acl modify / --groups proxmox-admins-ipa --roles Administrator
    pveum acl modify /vms --groups proxmox-operators-ipa --roles PVEVMUser
    pveum acl modify / --groups proxmox-auditors-ipa --roles PVEAuditor
    ```

    Add a realm sync job (Datacenter → Realms → Sync Jobs, hourly), so that disabled FreeIPA accounts lose access within an hour.
5. **WebAuthn:** Datacenter → Options → WebAuthn Settings: set the ID to the shared domain `intern.example.de`, so that keys work on every node name. Every human account registers a FIDO2 key under Datacenter → Permissions → Two Factor, plus a spare key. Always open the UI by name (`https://pve1.intern.example.de:8006`), never by IP: WebAuthn fails on IP addresses.
6. **API tokens for automation** with privilege separation, e.g. for Checkmk:

    ```
    pveum user add monitoring@pve --comment "Checkmk special agent"
    pveum user token add monitoring@pve checkmk --privsep 1
    pveum acl modify / --tokens 'monitoring@pve!checkmk' --roles PVEAuditor
    ```
7. **`root@pam` break-glass:** long password plus WebAuthn, sealed with the BMC passwords. Test a login while all IPA VMs are shut down.
8. **pveproxy certificate from the FreeIPA CA via ACME.** Enable ACME once on FreeIPA (`ipa-acme-manage enable`), then on each node:

    ```
    pvenode acme account register default pve-admin@intern.example.de
    #   Directory endpoints: choose "Custom", URL: https://ipa-ca.ipa.intern.example.de/acme/directory
    pvenode config set --acme domains=pve1.intern.example.de
    pvenode acme cert order
    ```

    The http-01 challenge needs the IPA servers to reach port 80 on the node (firewall rule in step 6). Proxmox renews automatically. Fallback without ACME: request a certificate with `ipa cert-request` for a host entry and upload it under Node → System → Certificates; renew it before expiry.
9. **UI only from the management VLAN:** enforced by the firewall in step 6. To narrow it further to two hardened jump hosts, see the [jump host guide](jumphost-airgap-en.md), step 6.

## Step 9: High availability

HA restarts guests on surviving nodes within minutes; affinity rules keep critical VMs, above all the three FreeIPA servers, on different nodes.

1. **Add resources** (only VMs on Ceph or the SAN tier):

    ```
    ha-manager add vm:201 --state started     # ipa1
    ha-manager add vm:202 --state started     # ipa2
    ha-manager add vm:203 --state started     # ipa3
    ```
2. **Rules.** Proxmox VE 9 replaces HA groups with rules; HA rules replace the legacy HA groups and provide node affinity and resource affinity capabilities:

    ```
    ha-manager rules add resource-affinity ipa-apart --resources vm:201,vm:202,vm:203 --affinity negative
    ha-manager rules config
    ```

    Node affinity rules (`ha-manager rules add node-affinity …`) pin VMs to preferred nodes where licensing or hardware requires it.
3. **Fencing:** HA uses a watchdog (softdog by default, or the BMC watchdog). A node that loses quorum resets itself before its guests start elsewhere. Never disable the watchdog on HA nodes.
4. **Maintenance mode** for planned work:

    ```
    ha-manager crm-command node-maintenance enable pve1
    ha-manager status          # wait until no HA resource runs on pve1
    ha-manager crm-command node-maintenance disable pve1
    ```

    For cluster-wide work (e.g. switch maintenance), Proxmox VE 9.2 adds the ability to "disarm" and "arm" the HA Manager cluster-wide.
5. **Test** a node failure in the acceptance phase (step 12), not in production.

## Step 10: Backups with Proxmox Backup Server

PBS stores encrypted, deduplicated backups on a SAN LUN and copies them to an offline medium, because the primary datastore shares the SAN with the second VM tier.

1. **Install PBS** on its own server with the same method as step 3 (answer file, Secure Boot, ZFS RAID1 boot) and harden it like step 4 (internal `pbs-trixie-no-subscription` repo, SSH, chrony, logging, firewall to allow 8007 from the backup and management networks only).
2. **Datastore on the SAN.** Connect `pbs1` to its own LUN `san-pbs01` via iSCSI multipath as in step 7, then:

    ```
    mkfs.xfs -L pbs-store1 /dev/mapper/san-pbs01
    mkdir -p /mnt/datastore/store1
    echo 'LABEL=pbs-store1 /mnt/datastore/store1 xfs defaults,_netdev,x-systemd.requires=multipathd.service 0 0' >> /etc/fstab
    mount /mnt/datastore/store1
    proxmox-backup-manager datastore create store1 /mnt/datastore/store1
    ```

    Use a separate LUN, ideally on separate SAN disks or a separate array from `san-vm01`.
3. **PBS user and token for PVE:**

    ```
    proxmox-backup-manager user create pve@pbs
    proxmox-backup-manager user generate-token pve@pbs cluster
    proxmox-backup-manager acl update /datastore/store1 DatastoreBackup --auth-id 'pve@pbs!cluster'
    proxmox-backup-manager cert info | grep Fingerprint
    ```
4. **Add PBS to PVE with client-side encryption:**

    ```
    pvesm add pbs pbs1 --server 10.50.0.21 --datastore store1 \
      --username 'pve@pbs!cluster' --password '<token secret>' \
      --fingerprint '<fingerprint>' --encryption-key autogen
    proxmox-backup-client key paperkey /etc/pve/priv/storage/pbs1.enc --output-format text
    ```

    Print the paper key twice, seal both copies, store them in two separate safes. Without this key no backup can be restored.
5. **Schedules:** daily backup job for all VMs (Datacenter → Backup, mode snapshot, storage `pbs1`), prune on PBS (e.g. keep-daily 14, keep-weekly 8, keep-monthly 12), garbage collection daily after prune, verify job weekly (re-verify after 30 days).
6. **Offline copy:** a removable datastore (USB/RDX disk) on `pbs1`, filled by a sync job from `store1` once a week and then removed and stored offline; rotate at least two media. PBS can unmount a removable datastore automatically after a sync job has finished. Alternatively a second PBS in another fire zone, or tape.
7. **Access:** LDAP realm to FreeIPA and WebAuthn on PBS as on PVE; `root@pam` sealed.
8. **Restore tests:** monthly one full VM restore to an isolated network and one single-file restore (file-restore in the UI).

## Step 11: Monitoring and logging

Every failure that threatens availability or backups raises an alert in Checkmk or via the PVE notification system before users notice it.

1. **Checkmk agent** on all nodes and `pbs1` (package from your Checkmk server, port 6556 only from the Checkmk server), plus the Proxmox VE special agent with the `monitoring@pve!checkmk` token from step 8.
2. **PVE notifications:** Datacenter → Notifications → add an SMTP target pointing at `smtp.intern.example.de`, and matchers for severities `error` and `warning` (backup failures, fencing, replication, package updates available).
3. **What to alert on:**

    | Condition | Source |
    | --- | --- |
    | Cluster not quorate, corosync link down | Checkmk special agent, `corosync-cfgtool -s` |
    | Ceph not `HEALTH_OK`, OSD down, > 75 % used | Checkmk Ceph checks |
    | Multipath with fewer than 2 active paths | Checkmk agent (`multipath -ll`) |
    | HA resource in error or fence event | PVE notifications |
    | Backup job failed, verify failed, datastore > 80 % | PVE/PBS notifications |
    | SMART errors, ZFS pool degraded | Checkmk agent, ZED mails |
    | pveproxy certificate expiring < 14 days | Checkmk certificate check |
    | Time offset > 50 ms | Checkmk NTP check |
4. **Logs** centrally via rsyslog (step 4); keep at least 90 days.

## Step 12: Acceptance

The cluster goes into production when every row below gives its expected result.

| Test | Expected result |
| --- | --- |
| Live-migrate a VM on Ceph and one on `san-vm` between all nodes | no interruption beyond a short pause |
| Power off `pve2` via BMC | quorum stays, HA VMs restart on `pve1`/`pve3` within ~2–3 min, `ipa1–3` stay on different nodes |
| Unplug corosync link0 on one node | `corosync-cfgtool -s` shows link1 carrying traffic, no fencing |
| Unplug one iSCSI path | `multipath -ll` shows 1 active path, VMs on `san-vm` keep running |
| Disconnect Ceph network on one node | OSDs of that node marked down, VMs keep running from replicas, HEALTH_WARN then recovery |
| Backup a VM and restore it to a new VM ID | VM boots, data identical |
| Single-file restore from a backup | file retrieved |
| Restore with the paper key on a fresh PBS client | decryption works |
| Login `mmuster-pve@ipa` with password and FIDO2 key | access with Administrator role |
| Login of a FreeIPA user outside the Proxmox groups | rejected |
| Shut down all IPA VMs, login as `root@pam` with key | works; cluster and guests unaffected |
| Open `https://pve1:8006` from outside the management VLAN | connection times out |
| Update `pve1` from the `testing` channel (step 13) | node returns, Ceph HEALTH_OK, no regressions |
| `ss -tulpn` on every node | only the listeners from step 4 |

## Step 13: Operations

| Task | Interval | How |
| --- | --- | --- |
| Package updates | monthly; security fixes promptly | New snapshot → `testing` on `pve1` for a few days → `production` → `pve2`, `pve3`, `pbs1` one by one, with [`update-proxmox/20-pve-node-update.sh`](../update-proxmox/20-pve-node-update.sh) |
| Kernel updates | with package updates | Reboot node by node; keep the previous kernel (`proxmox-boot-tool kernel list`) |
| Major upgrade (e.g. 9 → 10) | when released and tested | Official upgrade guide and checker script (`pve9to10`-style), Ceph first if required, one node at a time |
| Backups: prune, GC, verify | automatic | Check job results weekly |
| Offline backup copy | weekly | Mount removable datastore, sync, unmount, store offline |
| Restore test | monthly | Full VM and single file, documented |
| Certificates | automatic (ACME) | Check expiry alerts |
| Access review | quarterly | Members of `proxmox-*` groups, API tokens, registered FIDO2 keys, SSH keys in `/etc/pve/priv/authorized_keys` |
| Capacity review | quarterly | Ceph usage < 70 %, SAN LUNs, PBS datastore, RAM headroom for one node failure |
| Break-glass test | yearly | `root@pam` and BMC logins, reseal |

**Rolling update of one node** (by hand; automated in `update-proxmox/20-pve-node-update.sh`)

```
ha-manager crm-command node-maintenance enable pve1
# wait until ha-manager status shows no HA resources on pve1; migrate non-HA VMs by hand
ceph osd set noout
apt update && apt full-upgrade
reboot
# after the node is back:
pvecm status && ceph -s
ceph osd unset noout
ha-manager crm-command node-maintenance disable pve1
```

Never update more than one node at a time, and wait for `HEALTH_OK` before the next node.

**Emergencies**

- *One node lost:* remove it with `pvecm delnode pveN` and `pveceph` OSD/mon cleanup, reinstall from the answer file with the same name and IPs, join again (step 5), recreate mon/mgr/OSDs.
- *Quorum lost (two nodes down):* do not use `pvecm expected 1` on more than one node; bring nodes back first. Only in a documented emergency set expected votes on the surviving node.
- *Ceph degraded:* do not restart several nodes; let recovery finish; check `ceph health detail`.
- *Whole cluster lost:* reinstall three nodes, recreate Ceph, restore FreeIPA VMs first from PBS (paper key), then the rest by priority.
- *FreeIPA down:* log in as `root@pam`, restore or restart the IPA VMs; Proxmox itself keeps running.

## Accepted risks and open items

The hardening level is "Proxmox defaults plus targeted hardening", so instead of a CIS deviation list this table records the risks accepted on purpose.

| Item | Reason | Mitigation |
| --- | --- | --- |
| Root SSH between nodes | Required by Proxmox for migration and cluster tasks | Keys only, allowed only from management, corosync and migration networks |
| No host disk encryption | Unattended reboots | Physical access control, encrypted backups, disks wiped or destroyed on decommissioning |
| No-subscription repository | Decision for cost reasons | `testing` channel on one node first, PBS backups before updates, rollback to previous snapshot channel |
| PBS datastore on the same SAN as the second VM tier | Decision for available hardware | Separate LUN, weekly offline copy on removable media, restore tests |
| IP forwarding enabled on nodes | Needed for bridges and SDN | PVE firewall with default drop on host and VMs |
| Shared LVM tier without snapshots | Volume-chain snapshots are experimental | Backups via PBS; snapshot-heavy VMs stay on Ceph |
| FreeIPA runs on the cluster it authenticates | Single virtualization platform | `/etc/hosts`, `root@pam` and BMC access independent of FreeIPA; negative affinity for `ipa1–3` |

**To verify during the first build**

- [ ] Exact Ceph repository path and component for Ceph Tentacle on Trixie, and whether `pveceph install` overwrites `ceph.sources` (step 7).
- [ ] Answer-file key `root-password-hashed` and disk selection on the installed ISO version (`proxmox-auto-install-assistant validate-answer`).
- [ ] FreeIPA ACME directory URL and http-01 validation from the IPA servers to port 80 on the nodes (step 8).
- [ ] Vendor-specific multipath settings for the SAN and boot ordering of iSCSI, multipath and the PBS datastore mount.
- [ ] Directory layout of the copied POM medium on the internal mirror (step 2) and whether `proxmox-offline-mirror medium diff` reduces transfer size.
- [ ] Whether to switch the PVE firewall to the nftables backend.
- [ ] Checkmk special agent version compatibility with Proxmox VE 9.2.
- [ ] WebAuthn ID and origin settings for access via several node names (step 8).

## Sources

- [Proxmox Offline Mirror: offline media](https://pom.proxmox.com/offline-media.html)
- [Proxmox Offline Mirror: repository mirrors](https://pom.proxmox.com/offline-mirror.html)
- [Proxmox forum: Proxmox Offline Mirror FAQ](https://forum.proxmox.com/goto/post?id=500507)
- [Proxmox VE 9.2 release announcement](https://forum.proxmox.com/threads/proxmox-virtual-environment-9-2-available.183741/)
- [Proxmox VE 9.2 press release](https://www.proxmox.com/en/about/press-releases/proxmox-virtual-environment-9-2)
- [Proxmox wiki: Automated Installation](https://pve.proxmox.com/wiki/Automated_Installation)
- [Proxmox wiki: Upgrade from 8 to 9](https://pve.proxmox.com/wiki/Upgrade_from_8_to_9)
- [Proxmox wiki: Certificate Management](https://pve.proxmox.com/wiki/Certificate_Management)
- [ha-manager man page (HA rules)](https://pve.proxmox.com/pve-docs/ha-manager.1.html)
- [Pulumi Proxmox provider: HA rules](https://www.pulumi.com/registry/packages/proxmoxve/api-docs/harule/)
- [Proxmox forum: shared LVM + iSCSI multipath and volume-chain snapshots](https://forum.proxmox.com/goto/post?id=816140)
- [NetApp: LVM with iSCSI for Proxmox VE](https://docs.netapp.com/us-en/netapp-solutions-virtualization/proxmox/proxmox-ontap-iscsi.html)
- [Proxmox Backup Server roadmap](https://pbs.proxmox.com/wiki/Roadmap)
- [Proxmox Backup Server 4.2 release](https://forum.proxmox.com/threads/proxmox-backup-server-4-2-released.183130/)
- [Proxmox forum: internal ACME provider](https://forum.proxmox.com/goto/post?id=731803)
