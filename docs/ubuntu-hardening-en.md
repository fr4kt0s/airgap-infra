# Hardening Ubuntu Server 26.04 for containerized services

As of: 2026-11-29 · Generated from [`prompts/generate-ubuntu-hardening-guide.md`](../prompts/generate-ubuntu-hardening-guide.md) · Related: [FreeIPA guide](freeipa-airgap-rollout-en.md), [Proxmox guide](proxmox-airgap-rollout-en.md)

This guide hardens an Ubuntu Server 26.04 LTS VM to CIS Level 2 and runs GitLab and Artifactory on it as containers. Three container runtimes are described as variants: Podman rootless (recommended), Docker rootful and Docker rootless. The host is a FreeIPA client in the air-gapped environment of the other two guides.

## Decisions taken

| Topic | Decision | Day-to-day consequence |
| --- | --- | --- |
| Release | Ubuntu Server 26.04 LTS "Resolute Raccoon" | Standard support until April 2031 |
| Baseline | CIS Level 2 Server via OpenSCAP, scan + tailoring | Remediation only before services exist; afterwards scan-only, deviations documented |
| Platform | Proxmox VM, UEFI + Secure Boot, no disk encryption | Unattended reboots; data at rest relies on Proxmox access control and encrypted PBS backups |
| Container runtime | Three variants (section 7); Podman rootless recommended | Rootless variants: a container breakout lands in an unprivileged user, not root |
| Applications | GitLab and Artifactory (+ PostgreSQL) as containers | One hardening model for both; data on a separate disk |
| sudo | Ubuntu 26.04 ships sudo-rs; FreeIPA sudo rules need sudo.ws (variant A) or local rules (variant B) | See section 6 |
| Firewall | nftables only, ufw removed | One rule set; Docker rootful adds its own rules (section 7B) |

Ubuntu 26.04 LTS ships Linux 7.0 and is the first LTS with sudo-rs and rust-coreutils as defaults. The traditional GNU coreutils and the original sudo remain available as fallback.

**Example values**

| Item | Value |
| --- | --- |
| Host | `apps1.intern.example.de`, admin IP `10.20.1.10` |
| Service IPs (same NIC) | `10.20.1.11` = `gitlab.intern.example.de`, `10.20.1.12` = `artifactory.intern.example.de` |
| Admin VLAN | `10.10.0.0/24` |
| FreeIPA | `ipa1`–`ipa3.ipa.intern.example.de` = `10.20.0.11`–`.13` |
| Internal mirror | `repo.intern.example.de` (Ubuntu and Docker CE mirrors, channels `testing`/`production`; tooling in [`update-ubuntu/`](../update-ubuntu/README.md)) |
| Checkmk / log server / SMTP relay | `10.10.0.60` / `log.intern.example.de` / `smtp.intern.example.de` |
| Service user (rootless variants) | `svc-apps`, home `/srv/containers/svc-apps` |

## Step 1: Planning

Each service gets its own IP, so GitLab can use ports 22 and 443 like a normal server while the host's own SSH listens only on the admin IP.

**Ports**

| Port | Protocol | Destination IP | From | Purpose |
| --- | --- | --- | --- | --- |
| 22 | TCP | `10.20.1.10` | admin VLAN | SSH to the host (admins, Ansible) |
| 22 | TCP | `10.20.1.11` | clients | Git over SSH (GitLab) |
| 443 | TCP | `10.20.1.11` | clients | GitLab web, API, container registry if used |
| 443 | TCP | `10.20.1.12` | clients | Artifactory web and API |
| 6556 | TCP | `10.20.1.10` | `10.10.0.60` | Checkmk agent |

Outbound the host only needs: FreeIPA (53, 88, 464, 389, 636, 80, 443), NTP (123), the internal mirror (80), the log server (514), the SMTP relay (25).

**Disk layout** (CIS Level 2 requires separate partitions)

| Mount | Size | Options | Disk |
| --- | --- | --- | --- |
| `/boot/efi` | 1 GB | `umask=0077` | disk 1 |
| `/boot` | 2 GB | `nodev,nosuid,noexec` | disk 1 |
| `/` | 20 GB | – | disk 1, LVM `vg_sys` |
| `/home` | 5 GB | `nodev,nosuid` | disk 1 |
| `/tmp` | 5 GB | `nodev,nosuid,noexec` | disk 1 |
| `/var` | 15 GB | `nodev,nosuid` | disk 1 |
| `/var/tmp` | 5 GB | `nodev,nosuid,noexec` | disk 1 |
| `/var/log` | 10 GB | `nodev,nosuid,noexec` | disk 1 |
| `/var/log/audit` | 5 GB | `nodev,nosuid,noexec` | disk 1 |
| swap | 4 GB | – | disk 1 |
| `/srv/containers` | rest of disk 2 | `nodev,nosuid` | disk 2, LVM `vg_data` |

**Container runtime variants**

| | 7A Podman rootless | 7B Docker rootful | 7C Docker rootless |
| --- | --- | --- | --- |
| Daemon | none (systemd units via Quadlet) | `dockerd` as root | `dockerd` as `svc-apps` |
| Container breakout lands in | unprivileged `svc-apps` (subuid range) | root, reduced by `userns-remap` | unprivileged `svc-apps` |
| Compatibility with vendor compose files | good (`podman compose`), Quadlet preferred | full | good, some network/port limits |
| Ports < 1024 | nftables redirect (section 4) | direct | nftables redirect |
| Host IP forwarding | not needed | required (CIS deviation) | not needed |
| Firewall interaction | none, traffic enters as host sockets | Docker writes its own netfilter rules | none |
| Effort | medium | low | medium |
| Recommendation | **recommended** | only if a vendor requires Docker | if Docker CLI/compose is required |

## Step 2: Create the Proxmox VM

The VM gets UEFI with Secure Boot, a system disk and a separate data disk for containers; no vTPM is needed because the disks are not encrypted.

```
qm create 310 --name apps1 --ostype l26 --machine q35 \
  --bios ovmf --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=1 \
  --cpu x86-64-v3 --cores 4 --memory 16384 \
  --scsihw virtio-scsi-single \
  --scsi0 vm-ceph:80,iothread=1,discard=on \
  --scsi1 vm-ceph:300,iothread=1,discard=on \
  --net0 virtio,bridge=vmbr0,tag=20,firewall=1 \
  --rng0 source=/dev/urandom --agent enabled=1,fstrim_cloned_disks=1 \
  --ide2 cephfs:iso/ubuntu-26.04-live-server-amd64.iso,media=cdrom --boot 'order=scsi0;ide2'
```

- **Sizing:** GitLab needs at least 8 GB RAM, Artifactory 4–8 GB, PostgreSQL 2 GB; 16 GB total is the floor.
- **Proxmox firewall** on the VM NIC with the inbound rules from step 1, plus IP filter so the VM can only use its three IPs.
- **No USB, no audio, no SPICE clipboard.** Console via noVNC only.
- **Backups:** PBS backup of the whole VM daily, after the application backups (step 11). A snapshot rollback of this VM is acceptable (it is not replicated, unlike the FreeIPA servers).

## Step 3: Install Ubuntu with autoinstall

An autoinstall file creates the CIS partition layout, points APT at the internal mirror and installs a minimal server without snaps, so every host is identical.

1. **Verify the ISO** outside: `sha256sum -c SHA256SUMS` and `gpg --verify SHA256SUMS.gpg SHA256SUMS` against the Ubuntu CD image signing key, then transfer.
2. **Autoinstall file** `user-data` (served from the internal web server or on a second ISO labelled `CIDATA` with an empty `meta-data`):

    ```yaml
    #cloud-config
    autoinstall:
      version: 1
      locale: en_US.UTF-8
      keyboard: {layout: de}
      timezone: Europe/Berlin
      source: {id: ubuntu-server-minimal}
      identity:
        hostname: apps1
        username: breakglass
        password: "<hash from: openssl passwd -6>"
      ssh:
        install-server: true
        allow-pw: false
        authorized-keys:
          - "sk-ssh-ed25519@openssh.com AAAA... admin1-yubikey"
      apt:
        preserve_sources_list: false
        geoip: false
        fallback: abort
        primary:
          - arches: [default]
            uri: http://repo.intern.example.de/production/ubuntu
        security:
          - arches: [default]
            uri: http://repo.intern.example.de/production/ubuntu
      network:
        version: 2
        ethernets:
          ens18:
            addresses: [10.20.1.10/16, 10.20.1.11/16, 10.20.1.12/16]
            routes: [{to: default, via: 10.20.0.1}]
            nameservers:
              addresses: [10.20.0.11, 10.20.0.12, 10.20.0.13]
              search: [intern.example.de]
      storage:
        config:
          - {type: disk, id: d1, path: /dev/sda, ptable: gpt, wipe: superblock-recursive, grub_device: false}
          - {type: partition, id: p-efi, device: d1, size: 1G, flag: boot, grub_device: true}
          - {type: partition, id: p-boot, device: d1, size: 2G}
          - {type: partition, id: p-pv, device: d1, size: -1}
          - {type: lvm_volgroup, id: vg-sys, name: vg_sys, devices: [p-pv]}
          - {type: lvm_partition, id: lv-root, volgroup: vg-sys, name: root, size: 20G}
          - {type: lvm_partition, id: lv-home, volgroup: vg-sys, name: home, size: 5G}
          - {type: lvm_partition, id: lv-tmp, volgroup: vg-sys, name: tmp, size: 5G}
          - {type: lvm_partition, id: lv-var, volgroup: vg-sys, name: var, size: 15G}
          - {type: lvm_partition, id: lv-vartmp, volgroup: vg-sys, name: vartmp, size: 5G}
          - {type: lvm_partition, id: lv-log, volgroup: vg-sys, name: log, size: 10G}
          - {type: lvm_partition, id: lv-audit, volgroup: vg-sys, name: audit, size: 5G}
          - {type: lvm_partition, id: lv-swap, volgroup: vg-sys, name: swap, size: 4G}
          - {type: disk, id: d2, path: /dev/sdb, ptable: gpt, wipe: superblock-recursive}
          - {type: partition, id: p-data, device: d2, size: -1}
          - {type: lvm_volgroup, id: vg-data, name: vg_data, devices: [p-data]}
          - {type: lvm_partition, id: lv-cont, volgroup: vg-data, name: containers, size: -1}
          - {type: format, id: f-efi, volume: p-efi, fstype: fat32}
          - {type: format, id: f-boot, volume: p-boot, fstype: ext4}
          - {type: format, id: f-root, volume: lv-root, fstype: ext4}
          - {type: format, id: f-home, volume: lv-home, fstype: ext4}
          - {type: format, id: f-tmp, volume: lv-tmp, fstype: ext4}
          - {type: format, id: f-var, volume: lv-var, fstype: ext4}
          - {type: format, id: f-vartmp, volume: lv-vartmp, fstype: ext4}
          - {type: format, id: f-log, volume: lv-log, fstype: ext4}
          - {type: format, id: f-audit, volume: lv-audit, fstype: ext4}
          - {type: format, id: f-swap, volume: lv-swap, fstype: swap}
          - {type: format, id: f-cont, volume: lv-cont, fstype: xfs}
          - {type: mount, id: m-root, device: f-root, path: /}
          - {type: mount, id: m-boot, device: f-boot, path: /boot, options: "nodev,nosuid,noexec"}
          - {type: mount, id: m-efi, device: f-efi, path: /boot/efi, options: "umask=0077"}
          - {type: mount, id: m-home, device: f-home, path: /home, options: "nodev,nosuid"}
          - {type: mount, id: m-tmp, device: f-tmp, path: /tmp, options: "nodev,nosuid,noexec"}
          - {type: mount, id: m-var, device: f-var, path: /var, options: "nodev,nosuid"}
          - {type: mount, id: m-vartmp, device: f-vartmp, path: /var/tmp, options: "nodev,nosuid,noexec"}
          - {type: mount, id: m-log, device: f-log, path: /var/log, options: "nodev,nosuid,noexec"}
          - {type: mount, id: m-audit, device: f-audit, path: /var/log/audit, options: "nodev,nosuid,noexec"}
          - {type: mount, id: m-swap, device: f-swap, path: ""}
          - {type: mount, id: m-cont, device: f-cont, path: /srv/containers, options: "nodev,nosuid"}
      packages:
        - auditd
        - audispd-plugins
        - aide
        - apparmor-utils
        - chrony
        - nftables
        - libpam-pwquality
        - openscap-scanner
        - qemu-guest-agent
        - systemd-container
      updates: security
      late-commands:
        - curtin in-target -- apt-get purge -y snapd ufw cloud-init popularity-contest apport
        - curtin in-target -- systemctl enable qemu-guest-agent
    ```

    `noexec` on `/boot` breaks nothing at runtime; kernel updates write files there but execute nothing from it.
3. **Boot** with the ISO and the `CIDATA` medium, add `autoinstall` to the kernel command line if the installer asks. After the first boot check `mokutil --sb-state` (SecureBoot enabled), `cat /sys/kernel/security/lockdown` (shows `[integrity]` with Secure Boot), `findmnt -o TARGET,OPTIONS` (options as in the table).

## Step 4: Base hardening

The base hardening turns off everything the host does not need and locks down the parts every service relies on: packages, SSH, firewall, kernel, logging and time.

1. **Internal APT sources** `/etc/apt/sources.list.d/ubuntu.sources` (deb822):

    ```
    Types: deb
    URIs: http://repo.intern.example.de/production/ubuntu
    Suites: resolute resolute-updates resolute-security
    Components: main restricted universe
    Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
    ```

    Then `apt update && apt full-upgrade`. The mirror, its snapshots and channels, the Docker CE source and the update script are in [`update-ubuntu/`](../update-ubuntu/README.md); the test host uses `testing` instead of `production`.
2. **Remove what is not needed** and stop it from coming back:

    ```
    apt purge -y snapd ufw cloud-init apport popularity-contest landscape-common \
                 modemmanager multipath-tools lxd-installer ubuntu-pro-client 2>/dev/null || true
    apt-mark hold snapd
    rm -rf /snap /var/snap /var/lib/snapd
    systemctl disable --now motd-news.timer 2>/dev/null || true
    apt autoremove --purge -y
    ```

    If `apt` refuses to remove a package because a meta package depends on it, leave it and disable its services instead.
3. **SSH** listens only on the admin IP. Ubuntu starts sshd through socket activation; switch that off so `ListenAddress` is the only source of truth:

    ```
    systemctl disable --now ssh.socket
    systemctl enable --now ssh.service
    ```

    `/etc/ssh/sshd_config.d/00-hardening.conf`:

    ```
    ListenAddress 10.20.1.10
    PermitRootLogin no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PubkeyAuthentication yes
    GSSAPIAuthentication yes
    AllowGroups admins breakglass svc-ansible
    X11Forwarding no
    AllowTcpForwarding no
    AllowAgentForwarding no
    PermitTunnel no
    MaxAuthTries 3
    MaxSessions 4
    LoginGraceTime 30
    ClientAliveInterval 15
    ClientAliveCountMax 3
    Banner /etc/issue.net
    ```

    `admins` and `svc-ansible` are FreeIPA groups (step 6); create a local group `breakglass` with the local break-glass user so console-independent access survives an IPA outage. Test with a second session before closing the first: `sshd -t && systemctl restart ssh`.
4. **Firewall: nftables only.** `/etc/nftables.conf`:

    ```
    #!/usr/sbin/nft -f
    flush ruleset

    define ADMIN   = 10.10.0.0/24
    define CLIENTS = 10.0.0.0/8
    define IPA     = { 10.20.0.11, 10.20.0.12, 10.20.0.13 }
    define CHECKMK = 10.10.0.60
    define REPO    = 10.20.0.30    # repo.intern.example.de – adjust
    define LOG     = 10.20.0.31    # log.intern.example.de – adjust
    define SMTP    = 10.20.0.32    # smtp.intern.example.de – adjust

    table inet filter {
        chain input {
            type filter hook input priority filter; policy drop;
            iif lo accept
            ct state established,related accept
            ct state invalid drop
            ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 10/second accept
            ip saddr $ADMIN ip daddr 10.20.1.10 tcp dport 22 accept
            ip saddr $CHECKMK ip daddr 10.20.1.10 tcp dport 6556 accept
            # Service ports. Rootless variants: traffic arrives on the redirected high ports.
            ip saddr $CLIENTS ip daddr 10.20.1.11 tcp dport { 22, 443, 2222, 8443 } accept
            ip saddr $CLIENTS ip daddr 10.20.1.12 tcp dport { 443, 9443 } accept
            log prefix "nft-in-drop: " limit rate 5/minute drop
        }
        chain forward {
            type filter hook forward priority filter; policy drop;
        }
        chain output {
            type filter hook output priority filter; policy drop;
            oif lo accept
            ct state established,related accept
            ip daddr $IPA tcp dport { 53, 80, 88, 389, 443, 464, 636 } accept
            ip daddr $IPA udp dport { 53, 88, 464 } accept
            udp dport 123 accept
            ip daddr $REPO tcp dport 80 accept
            ip daddr $LOG tcp dport 514 accept
            ip daddr $SMTP tcp dport 25 accept
            log prefix "nft-out-drop: " limit rate 5/minute drop
        }
    }

    # Rootless variants (7A, 7C): map privileged service ports to unprivileged ones.
    table ip nat {
        chain prerouting {
            type nat hook prerouting priority dstnat;
            ip daddr 10.20.1.11 tcp dport 443 redirect to :8443
            ip daddr 10.20.1.11 tcp dport 22  redirect to :2222
            ip daddr 10.20.1.12 tcp dport 443 redirect to :9443
        }
    }
    ```

    The rule set uses IP addresses on purpose: host names would be resolved once at load time and fail if DNS is not up yet at boot. Enable with `systemctl enable --now nftables`. For variant 7B, drop the `nat` table and the `forward` chain: Docker manages forwarding itself (section 7B).
5. **Kernel parameters** `/etc/sysctl.d/60-hardening.conf`:

    ```
    kernel.kptr_restrict = 2
    kernel.dmesg_restrict = 1
    kernel.yama.ptrace_scope = 2
    kernel.unprivileged_bpf_disabled = 1
    net.core.bpf_jit_harden = 2
    kernel.kexec_load_disabled = 1
    kernel.sysrq = 0
    kernel.randomize_va_space = 2
    kernel.perf_event_paranoid = 3
    fs.protected_hardlinks = 1
    fs.protected_symlinks = 1
    fs.protected_fifos = 2
    fs.protected_regular = 2
    fs.suid_dumpable = 0
    kernel.apparmor_restrict_unprivileged_userns = 1
    kernel.apparmor_restrict_unprivileged_unconfined = 1
    net.ipv4.ip_forward = 0
    net.ipv4.conf.all.rp_filter = 1
    net.ipv4.conf.default.rp_filter = 1
    net.ipv4.conf.all.accept_redirects = 0
    net.ipv4.conf.default.accept_redirects = 0
    net.ipv4.conf.all.secure_redirects = 0
    net.ipv4.conf.all.send_redirects = 0
    net.ipv4.conf.default.send_redirects = 0
    net.ipv4.conf.all.accept_source_route = 0
    net.ipv4.conf.all.log_martians = 1
    net.ipv4.icmp_echo_ignore_broadcasts = 1
    net.ipv4.icmp_ignore_bogus_error_responses = 1
    net.ipv4.tcp_syncookies = 1
    net.ipv6.conf.all.disable_ipv6 = 1
    net.ipv6.conf.default.disable_ipv6 = 1
    ```

    `kernel.yama.ptrace_scope = 2` lets only root debug processes; use `1` if developers need `gdb` on this host. `net.ipv4.ip_forward = 1` only for variant 7B. `sysctl --system` applies the file.
6. **Kernel modules** not needed on a server VM, `/etc/modprobe.d/60-hardening.conf`:

    ```
    install cramfs /bin/false
    install freevxfs /bin/false
    install hfs /bin/false
    install hfsplus /bin/false
    install jffs2 /bin/false
    install squashfs /bin/false
    install udf /bin/false
    install usb-storage /bin/false
    install dccp /bin/false
    install sctp /bin/false
    install rds /bin/false
    install tipc /bin/false
    install bluetooth /bin/false
    install firewire-core /bin/false
    ```

    Do not block `overlay`, `br_netfilter` or `veth`: the container runtimes need them.
7. **AppArmor** stays enforcing: `aa-status` must show `apparmor module is loaded` and no profiles in complain mode except ones you put there on purpose. The two `apparmor_restrict_unprivileged_*` settings above keep user namespaces limited to programs whose profile allows them; the rootless variants add exactly such a profile (section 7). Do not set `kernel.apparmor_restrict_unprivileged_userns = 0`, the workaround many forum posts suggest.
8. **Password and lockout policy for local accounts** (FreeIPA accounts follow the IPA policy):

    `/etc/security/pwquality.conf`:

    ```
    minlen = 14
    minclass = 4
    maxrepeat = 3
    dictcheck = 1
    enforce_for_root
    ```

    `/etc/security/faillock.conf`:

    ```
    deny = 5
    unlock_time = 900
    even_deny_root
    root_unlock_time = 60
    ```

    Enable faillock in the PAM stack with `pam-auth-update` (create a profile in `/usr/share/pam-configs/` that adds `pam_faillock.so preauth` and `authfail` lines if your release does not ship one), then test a wrong password with the `breakglass` account at the console.
9. **auditd.** `/etc/audit/rules.d/50-hardening.rules`:

    ```
    -D
    -b 8192
    -f 1
    -w /etc/passwd -p wa -k identity
    -w /etc/group -p wa -k identity
    -w /etc/shadow -p wa -k identity
    -w /etc/gshadow -p wa -k identity
    -w /etc/sudoers -p wa -k scope
    -w /etc/sudoers.d/ -p wa -k scope
    -w /etc/ssh/sshd_config -p wa -k sshd
    -w /etc/ssh/sshd_config.d/ -p wa -k sshd
    -w /etc/sssd/ -p wa -k sssd
    -w /etc/nftables.conf -p wa -k firewall
    -w /etc/sysctl.d/ -p wa -k sysctl
    -w /var/log/sudo.log -p wa -k sudo_log
    -a always,exit -F arch=b64 -S adjtimex,settimeofday,clock_settime -k time-change
    -a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules
    -a always,exit -F arch=b64 -S mount -F auid>=1000 -F auid!=unset -k mounts
    -a always,exit -F arch=b64 -S execve -C uid!=euid -F euid=0 -k privilege-escalation
    -w /usr/bin/podman -p x -k containers
    -w /usr/bin/docker -p x -k containers
    -w /usr/bin/dockerd -p x -k containers
    -w /etc/docker/ -p wa -k containers
    -w /etc/containers/ -p wa -k containers
    -e 2
    ```

    `-e 2` makes the rules immutable until the next reboot. In `/etc/audit/auditd.conf` set `max_log_file = 50`, `num_logs = 10`, `space_left_action = email`, `action_mail_acct = root`, `admin_space_left_action = single` (CIS L2; switches to single-user mode if the audit disk fills up – accept that or choose `suspend`). Load with `augenrules --load` and reboot once.
10. **AIDE** initialised after the host is configured, excluding container data that changes constantly. `/etc/aide/aide.conf.d/90-local`:

    ```
    !/srv/containers
    !/var/lib/containers
    !/var/lib/docker
    !/run
    ```

    ```
    aideinit -y -f
    systemctl enable --now dailyaidecheck.timer
    ```
11. **Logging.** `/etc/systemd/journald.conf.d/60-local.conf`:

    ```
    [Journal]
    Storage=persistent
    Compress=yes
    ForwardToSyslog=yes
    SystemMaxUse=2G
    ```

    `/etc/rsyslog.d/90-remote.conf`: `*.* @@log.intern.example.de:514`. Restart `systemd-journald` and `rsyslog`.
12. **Time:** `/etc/chrony/sources.d/internal.sources` with `server ntp1.intern.example.de iburst` and `server ntp2.intern.example.de iburst`; comment out all `pool` and other `server` lines in `/etc/chrony/chrony.conf` and the files it includes; `systemctl restart chrony && chronyc sources`.
13. **Core dumps off:** `/etc/systemd/coredump.conf.d/60-off.conf` with `[Coredump]`, `Storage=none`, `ProcessSizeMax=0`, and `* hard core 0` in `/etc/security/limits.d/60-core.conf`.
14. **Automatic updates:** keep `unattended-upgrades` for the security pocket only. It pulls from the `production` channel, so only tested packages arrive. Never reboot automatically, and exclude the container runtime so containers do not restart unexpectedly. `/etc/apt/apt.conf.d/52unattended-upgrades-local`:

    ```
    Unattended-Upgrade::Allowed-Origins { "Ubuntu:resolute-security"; };
    Unattended-Upgrade::Package-Blacklist { "podman"; "crun"; "docker.io"; "docker-ce"; "containerd"; "containerd.io"; };
    Unattended-Upgrade::Automatic-Reboot "false";
    ```
15. **Banners and small items:** legal notice in `/etc/issue` and `/etc/issue.net`; `cron` and `at` limited to root (`echo root > /etc/cron.allow; echo root > /etc/at.allow; rm -f /etc/cron.deny /etc/at.deny`); `umask 027` in `/etc/login.defs` (`UMASK 027`).

## Step 5: OpenSCAP scan, remediation and tailoring

The CIS profile is applied once before any container runtime is installed; afterwards the host is only scanned, with a tailoring file that removes the rules the services must break.

> Detailed walk-through – bringing SSG and OVAL content into the air gap, manual and scheduled scans, reading reports, vulnerability scans, Checkmk integration: [OpenSCAP tutorial](openscap-airgap-tutorial-en.md), tooling in [`scap/`](../scap/).

1. **Content.** The scap-security-guide package in the Ubuntu archive may lag behind. SCAP content for Ubuntu 26.04 exists upstream as `ssg-ubuntu2604-ds.xml`, for example in the US Government Configuration Baseline for Ubuntu 26.04 published in the NIST National Checklist Program. Outside the air gap, download the newest scap-security-guide release, verify its checksum, transfer it and unpack to `/opt/ssg`.
2. **Profiles available:**

    ```
    oscap info /opt/ssg/ssg-ubuntu2604-ds.xml | grep -i profile
    ```

    Use `xccdf_org.ssgproject.content_profile_cis_level2_server` if it is listed. If the content does not yet contain a CIS profile for 26.04, scan with the profiles it does contain and implement the CIS Level 2 controls from this guide by hand; switch to the CIS profile when it appears and rescan.
3. **Baseline scan and remediation script** (before step 7):

    ```
    DS=/opt/ssg/ssg-ubuntu2604-ds.xml
    P=xccdf_org.ssgproject.content_profile_cis_level2_server
    oscap xccdf eval --profile $P --results /root/cis-before.xml --report /root/cis-before.html $DS
    oscap xccdf generate fix --fix-type bash --profile $P --result-id "" /root/cis-before.xml > /root/cis-fix.sh
    ```

    Read `/root/cis-fix.sh` before running it. Remove fixes that conflict with this guide (e.g. ones that reinstall `ufw` or disable GSSAPI for SSH), run it, reboot, scan again.
4. **Tailoring file** for the deviations from section 14. It is maintained in Git, not written on the host: role [`tailoring/roles/ubuntu-app.yaml`](../tailoring/roles/ubuntu-app.yaml) (firewall alternative nftables instead of ufw/iptables, journald forwarding to rsyslog, GSSAPI for SSH), host [`tailoring/hosts/apps1.yaml`](../tailoring/hosts/apps1.yaml) (add `sysctl_net_ipv4_ip_forward` for variant 7B). The list is provisional until the first scan with 26.04 content; take the exact IDs from that report and change the YAML as described in [`tailoring/README.md`](../tailoring/README.md). Install the built file as `/etc/scap/tailoring.xml`.
5. **Scan-only from now on:**

    ```
    oscap xccdf eval --tailoring-file /etc/scap/tailoring.xml \
      --profile xccdf_org.ssgproject.content_profile_ubuntu_app_cis_l2 \
      --report /root/cis-$(date +%F).html $DS
    ```

    Never run `--remediate` on a host with running services.

## Step 6: FreeIPA client, sudo and certificates

The host joins FreeIPA for logins, HBAC and certificates; because sudo-rs cannot read FreeIPA sudo rules, one of two sudo variants is chosen here.

1. **Enroll** with a one-time password (FreeIPA guide, step 9):

    ```
    # on an admin workstation
    ipa host-add apps1.intern.example.de --random
    ipa hostgroup-add-member app-servers --hosts=apps1.intern.example.de
    # on apps1
    apt install freeipa-client
    ipa-client-install --mkhomedir --domain=ipa.intern.example.de --password='<one-time password>'
    ```

    HBAC: a rule `admins-app-servers` (group `admins`, host group `app-servers`, service `sshd`) and one for `svc-ansible`; `allow_all` is already disabled.
2. **sudo.** sudo-rs only reads the sudoers files and does not load sudo rules from SSSD; upstream does not support other sudoers sources such as sudoers.ldap. Choose one variant:

    - **Variant A – classic sudo with central rules (recommended).** Switch back to the original implementation and keep the FreeIPA sudo rules:

        ```
        ls -l /usr/bin/sudo.ws || apt install sudo      # classic implementation present?
        update-alternatives --config sudo               # choose /usr/bin/sudo.ws
        grep '^sudoers' /etc/nsswitch.conf              # must contain: sudoers: files sss
        ```
    - **Variant B – keep sudo-rs with local rules.** Leave sudo-rs and deploy `/etc/sudoers.d/` files from configuration management (Ansible), e.g. `%admins ALL=(ALL:ALL) ALL`. FreeIPA sudo rules then have no effect on this host.

    In both variants, sudo for admins runs via the passkey-issued Kerberos ticket: in `/etc/sssd/sssd.conf`, section `[domain/ipa.intern.example.de]`, set `pam_gssapi_services = sudo, sudo-i` and `pam_gssapi_indicators_map = sudo:passkey, sudo-i:passkey`, put `auth sufficient pam_sss_gss.so` first in `/etc/pam.d/sudo` and `/etc/pam.d/sudo-i`, restart `sssd`. Test with `sudo -l` from a session that arrived with a forwarded ticket.
3. **Service principals and certificates** for the two service names:

    ```
    # on an admin workstation
    ipa service-add HTTP/gitlab.intern.example.de
    ipa service-add HTTP/artifactory.intern.example.de
    ipa service-add-host HTTP/gitlab.intern.example.de --hosts=apps1.intern.example.de
    ipa service-add-host HTTP/artifactory.intern.example.de --hosts=apps1.intern.example.de
    ```

    ```
    # on apps1
    install -d -m 0750 /etc/ssl/apps
    ipa-getcert request -K HTTP/gitlab.intern.example.de -D gitlab.intern.example.de \
      -f /etc/ssl/apps/gitlab.crt -k /etc/ssl/apps/gitlab.key \
      -C "/usr/local/sbin/apps-cert-deploy gitlab"
    ipa-getcert request -K HTTP/artifactory.intern.example.de -D artifactory.intern.example.de \
      -f /etc/ssl/apps/artifactory.crt -k /etc/ssl/apps/artifactory.key \
      -C "/usr/local/sbin/apps-cert-deploy artifactory"
    getcert list | grep -E 'status|subject|expires'
    ```

    `/usr/local/sbin/apps-cert-deploy` (mode 0750, root) copies the renewed files to where the containers read them and reloads the service. Set `RUNTIME` to the variant you use:

    ```bash
    #!/usr/bin/env bash
    set -euo pipefail
    app=$1                       # gitlab | artifactory
    RUNTIME=podman-rootless      # podman-rootless | docker | docker-rootless
    U=svc-apps; H=/srv/containers/$U
    case $app in
      gitlab)      dst=$H/gitlab/config/ssl;  name=gitlab.intern.example.de ;;
      artifactory) dst=$H/artifactory/proxy/ssl; name=artifactory.intern.example.de ;;
    esac
    [[ $RUNTIME == docker ]] && dst=${dst/$H/\/srv\/containers}
    install -d -m 0750 "$dst"
    install -m 0640 /etc/ssl/apps/$app.crt "$dst/$name.crt"
    install -m 0640 /etc/ssl/apps/$app.key "$dst/$name.key"
    cat /etc/ipa/ca.crt >> "$dst/$name.crt"
    case $RUNTIME in
      podman-rootless)
        chown -R "$U:$U" "$dst"
        if [[ $app == gitlab ]]; then
          systemd-run --quiet --wait --machine="$U@" --user podman exec gitlab gitlab-ctl hup nginx
        else
          systemd-run --quiet --wait --machine="$U@" --user podman exec artifactory-proxy nginx -s reload
        fi ;;
      docker-rootless)
        chown -R "$U:$U" "$dst"
        c=$([[ $app == gitlab ]] && echo gitlab || echo artifactory-proxy)
        cmd=$([[ $app == gitlab ]] && echo "gitlab-ctl hup nginx" || echo "nginx -s reload")
        sudo -u "$U" DOCKER_HOST="unix:///run/user/$(id -u $U)/docker.sock" docker exec "$c" $cmd ;;
      docker)
        c=$([[ $app == gitlab ]] && echo gitlab || echo artifactory-proxy)
        cmd=$([[ $app == gitlab ]] && echo "gitlab-ctl hup nginx" || echo "nginx -s reload")
        docker exec "$c" $cmd ;;
    esac
    ```

## Step 7: Container runtime – three variants

Pick one variant per host; steps 8–10 show the files for each.

**Common to the rootless variants (7A, 7C):** a local system user owns all containers. It is local on purpose, so services start even when FreeIPA is down.

```
useradd --system --create-home --home-dir /srv/containers/svc-apps --shell /usr/sbin/nologin svc-apps
usermod --add-subuids 200000-265535 --add-subgids 200000-265535 svc-apps
loginctl enable-linger svc-apps
mkdir -p /etc/systemd/system/user@.service.d
printf '[Service]\nDelegate=cpu cpuset io memory pids\n' > /etc/systemd/system/user@.service.d/delegate.conf
systemctl daemon-reload
```

Run commands as this user with `systemd-run --machine=svc-apps@ --user --pty <command>` or `machinectl shell svc-apps@` (package `systemd-container`); `sudo -u` alone does not set up the user's systemd session.

### 7A Podman rootless (recommended)

1. **Packages:** `apt install podman passt uidmap crun netavark aardvark-dns`. Podman uses `pasta` from the `passt` package for rootless networking; `aardvark-dns` resolves container names inside `apps.network`.
2. **AppArmor and user namespaces.** With `kernel.apparmor_restrict_unprivileged_userns = 1`, only programs whose AppArmor profile contains a `userns` rule may create user namespaces. Check whether Ubuntu already ships one for Podman:

    ```
    grep -l 'userns' /etc/apparmor.d/* | xargs grep -l -E 'podman|crun' 2>/dev/null
    ```

    If none is listed, add a minimal profile in the same style Docker documents for rootlesskit, `/etc/apparmor.d/usr.bin.podman-userns`:

    ```
    abi <abi/4.0>,
    include <tunables/global>

    "/usr/bin/podman" flags=(unconfined) {
      userns,
      include if exists <local/usr.bin.podman-userns>
    }
    ```

    `apparmor_parser -r /etc/apparmor.d/usr.bin.podman-userns`, then as `svc-apps`: `podman info` must work without `userns_create` denials in `journalctl -k`.
3. **Configuration** `/srv/containers/svc-apps/.config/containers/containers.conf`:

    ```
    [containers]
    log_driver = "journald"
    no_hosts = false
    default_ulimits = ["nofile=65536:65536"]
    pids_limit = 4096

    [engine]
    events_logger = "journald"
    ```

    Storage stays in the default rootless location `~/.local/share/containers/storage`, which is on `/srv/containers`.
4. **Network** for the application containers, Quadlet file `~/.config/containers/systemd/apps.network`:

    ```
    [Network]
    Subnet=10.89.10.0/24
    Gateway=10.89.10.1
    ```
5. **Units** live in `~/.config/containers/systemd/` (sections 9 and 10); activate with `systemctl --user daemon-reload` as `svc-apps`. Quadlet generates services that start at boot thanks to lingering.
6. **Ports:** containers publish on `10.20.1.11:8443`, `10.20.1.11:2222`, `10.20.1.12:9443`; the `nat` table from step 4 redirects 443/22 there. No sysctl change for unprivileged ports is needed.

### 7B Docker rootful

1. **Packages** from the Ubuntu archive (no extra repository needed): `apt install docker.io docker-compose-v2`. Alternatively Docker CE from the internal Docker CE mirror (source file in [`update-ubuntu/README.md`](../update-ubuntu/README.md)); then use its package names (`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-compose-plugin`).
2. **Daemon** `/etc/docker/daemon.json`:

    ```json
    {
      "data-root": "/srv/containers/docker",
      "userns-remap": "default",
      "no-new-privileges": true,
      "icc": false,
      "live-restore": true,
      "userland-proxy": false,
      "ip": "127.0.0.1",
      "log-driver": "journald",
      "default-ulimits": { "nofile": { "Name": "nofile", "Soft": 65536, "Hard": 65536 } },
      "default-pids-limit": 4096
    }
    ```

    - `userns-remap` maps container root to an unprivileged host UID range (`dockremap` in `/etc/subuid`); volume directories must be owned by that range.
    - `"ip": "127.0.0.1"` makes every published port bind to localhost unless a service names an IP explicitly, so nothing is exposed by accident.
    - `systemctl restart docker && docker info | grep -iE 'userns|root dir|logging'`.
3. **IP forwarding** must be on: set `net.ipv4.ip_forward = 1` in the sysctl file and document it as a deviation.
4. **Firewall.** Docker writes its own netfilter rules for published ports; this traffic does not pass the `input` chain of your nftables ruleset (and would also bypass ufw). Control it in two ways: bind published ports to the service IPs only (sections 9, 10), and restrict sources in Docker's `DOCKER-USER` chain with a small unit that runs after Docker:

    ```
    # /etc/systemd/system/docker-user-rules.service
    [Unit]
    Description=Restrict access to Docker published ports
    After=docker.service
    Requires=docker.service

    [Service]
    Type=oneshot
    ExecStart=/usr/sbin/iptables -F DOCKER-USER
    ExecStart=/usr/sbin/iptables -A DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    ExecStart=/usr/sbin/iptables -A DOCKER-USER -s 10.0.0.0/8 -d 10.20.1.11 -p tcp -m multiport --dports 22,443 -j RETURN
    ExecStart=/usr/sbin/iptables -A DOCKER-USER -s 10.0.0.0/8 -d 10.20.1.12 -p tcp --dport 443 -j RETURN
    ExecStart=/usr/sbin/iptables -A DOCKER-USER -i br+ -j RETURN
    ExecStart=/usr/sbin/iptables -A DOCKER-USER -j DROP
    RemainAfterExit=yes

    [Install]
    WantedBy=multi-user.target
    ```

    The rule `-i br+ -j RETURN` lets containers reach anything the host can route to. For tighter egress, replace it with rules that allow only the IPA servers and the SMTP relay. Remove the `nat` table and the `forward` chain from `/etc/nftables.conf` for this variant, keep `input` and `output`. Check the result with `nft list ruleset` after Docker has started.
5. **The `docker` group stays empty.** Membership equals root. Admins use `sudo docker …`.
6. **Never expose the Docker socket** over TCP or into containers.
7. **Compose files** in `/srv/containers/compose/<app>/compose.yaml`, mode 0750 root; `restart: unless-stopped` brings containers back after reboots.

### 7C Docker rootless

1. **Packages** from the internal Docker CE mirror: `apt install docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-ce-rootless-extras uidmap`. When `docker-ce-rootless-extras` comes from the deb package, the AppArmor profile for `rootlesskit` is already bundled with Ubuntu's `apparmor` package; no manual profile is needed.
2. **Disable the rootful daemon:** `systemctl disable --now docker.service docker.socket containerd.service`.
3. **Install the rootless daemon as `svc-apps`:**

    ```
    systemd-run --machine=svc-apps@ --user --pty dockerd-rootless-setuptool.sh install
    systemd-run --machine=svc-apps@ --user --pty systemctl --user enable --now docker
    ```

    The socket is `unix:///run/user/<uid of svc-apps>/docker.sock`; set `DOCKER_HOST` accordingly when working as that user.
4. **Daemon** `~svc-apps/.config/docker/daemon.json`:

    ```json
    {
      "data-root": "/srv/containers/svc-apps/docker",
      "no-new-privileges": true,
      "icc": false,
      "log-driver": "journald",
      "default-pids-limit": 4096
    }
    ```
5. **Ports and source IPs.** Publish on the high ports (8443, 2222, 9443) like 7A; the `nat` table redirects. The default rootlesskit port driver hides the client's source IP from the container, which affects GitLab's rate limiting and audit logs. Check the port drivers your `dockerd-rootless.sh` version offers and prefer one that preserves source IPs, at the cost of throughput.

## Step 8: Common container hardening

Every image is pinned by digest, every container gets the smallest set of privileges it runs with, and secrets never sit in unit files.

1. **Image transfer and pinning.** Outside, copy each image by digest into an archive and record the checksum:

    ```
    skopeo inspect docker://docker.io/gitlab/gitlab-ce:<version>-ce.0 | grep -m1 Digest
    skopeo copy docker://docker.io/gitlab/gitlab-ce@sha256:<digest> \
      docker-archive:gitlab-ce-<version>.tar:docker.io/gitlab/gitlab-ce:<version>-ce.0
    sha256sum gitlab-ce-<version>.tar > gitlab-ce-<version>.tar.sha256
    ```

    Inside: `sha256sum -c`, then load (`podman load -i …` as `svc-apps`, or `docker load -i …`). Reference images by digest in units and compose files, never by `:latest`. Once Artifactory runs, it can serve as the internal registry for later images.
2. **Least privilege per container:**

    | Container | User inside | Capabilities | Root filesystem | Notes |
    | --- | --- | --- | --- | --- |
    | GitLab | root (Omnibus runs several services) | runtime default | writable | rootless variants map it to an unprivileged UID; `no-new-privileges` |
    | Artifactory | 1030 | drop all | writable data volume only | `no-new-privileges` |
    | PostgreSQL | 999 (`--user 999:999`, data dir pre-owned) | drop all | writable data volume only | not published to the host |
    | nginx proxy for Artifactory | 101 (unprivileged image) | drop all | read-only + tmpfs `/tmp` | listens on 8443 inside |
3. **Limits:** memory and PID limits on every container (GitLab 8 GB, Artifactory 6 GB, PostgreSQL 2 GB, proxy 256 MB); cgroup delegation for the rootless user is set in section 7.
4. **Secrets:** Podman secrets (`printf '%s' "$PW" | podman secret create artifactory_db_pw -`) or, for Docker, files in `/srv/containers/compose/<app>/secrets/` with mode 0600 referenced via `env_file`. Generate passwords with `openssl rand -base64 32` and keep a sealed copy.
5. **No automatic image updates** (no `AutoUpdate=`, no Watchtower); updates follow section 13.

## Step 9: GitLab container

GitLab runs from the official image with its own nginx terminating TLS on the GitLab service IP, Git over SSH on port 22 of the same IP, and LDAP to FreeIPA.

1. **Directories** (paths for 7A/7C; for 7B replace `/srv/containers/svc-apps` with `/srv/containers`):

    ```
    install -d -o svc-apps -g svc-apps /srv/containers/svc-apps/gitlab/{config,logs,data,backups}
    ```

    For 7B with `userns-remap`, chown the directories to the first UID/GID of the `dockremap` range from `/etc/subuid`.
2. **`gitlab/config/gitlab.rb`** (excerpt; the LDAP block is in the FreeIPA guide, step 12):

    ```ruby
    external_url 'https://gitlab.intern.example.de'
    letsencrypt['enable'] = false
    nginx['ssl_certificate'] = '/etc/gitlab/ssl/gitlab.intern.example.de.crt'
    nginx['ssl_certificate_key'] = '/etc/gitlab/ssl/gitlab.intern.example.de.key'
    nginx['ssl_protocols'] = 'TLSv1.2 TLSv1.3'
    nginx['redirect_http_to_https'] = true
    gitlab_rails['gitlab_shell_ssh_port'] = 22
    gitlab_rails['usage_ping_enabled'] = false
    gitlab_rails['smtp_enable'] = true
    gitlab_rails['smtp_address'] = 'smtp.intern.example.de'
    gitlab_rails['smtp_port'] = 25
    prometheus_monitoring['enable'] = false
    gitlab_rails['backup_keep_time'] = 604800
    # LDAP to FreeIPA: see FreeIPA guide, step 12
    ```

    After the first start: Admin → Settings → General → Sign-up restrictions: sign-up off; Admin → Settings → Metrics and profiling: Service Ping off.
3. **7A Podman rootless** – `~/.config/containers/systemd/gitlab.container`:

    ```
    [Unit]
    Description=GitLab
    After=network-online.target

    [Container]
    Image=docker.io/gitlab/gitlab-ce@sha256:<digest>
    Pull=never
    ContainerName=gitlab
    HostName=gitlab.intern.example.de
    Network=apps.network
    PublishPort=10.20.1.11:8443:443
    PublishPort=10.20.1.11:2222:22
    Volume=%h/gitlab/config:/etc/gitlab
    Volume=%h/gitlab/logs:/var/log/gitlab
    Volume=%h/gitlab/data:/var/opt/gitlab
    Volume=%h/gitlab/backups:/var/opt/gitlab/backups
    NoNewPrivileges=true
    PodmanArgs=--shm-size=256m --memory=8g --pids-limit=4096

    [Service]
    Restart=always
    TimeoutStartSec=900

    [Install]
    WantedBy=default.target
    ```

    GitLab needs at least 256 MB for `/dev/shm`; the default of 64 MB causes errors when writing Prometheus metric files.
4. **7B / 7C Docker** – `compose.yaml`:

    ```yaml
    services:
      gitlab:
        image: docker.io/gitlab/gitlab-ce@sha256:<digest>
        container_name: gitlab
        hostname: gitlab.intern.example.de
        restart: unless-stopped
        ports:
          - "10.20.1.11:443:443"     # 7C: "10.20.1.11:8443:443"
          - "10.20.1.11:22:22"       # 7C: "10.20.1.11:2222:22"
        volumes:
          - ./config:/etc/gitlab
          - ./logs:/var/log/gitlab
          - ./data:/var/opt/gitlab
          - ./backups:/var/opt/gitlab/backups
        shm_size: "256m"
        mem_limit: 8g
        pids_limit: 4096
        security_opt:
          - no-new-privileges:true
        logging:
          driver: journald
    ```
5. **Start and check:** first start takes several minutes; then `curl -k --resolve gitlab.intern.example.de:443:10.20.1.11 https://gitlab.intern.example.de/-/readiness` from the host and `ssh -T git@gitlab.intern.example.de` from a client.
6. **Backups** (systemd timer, nightly before the PBS job):

    ```
    podman exec gitlab gitlab-backup create STRATEGY=copy        # or: docker exec gitlab …
    tar czf /srv/containers/svc-apps/gitlab/backups/config-$(date +%F).tgz \
      -C /srv/containers/svc-apps/gitlab config/gitlab.rb config/gitlab-secrets.json
    ```

    `gitlab-secrets.json` is not part of the application backup; without it, encrypted data (CI variables, 2FA) cannot be restored.

## Step 10: Artifactory with PostgreSQL

Artifactory runs as UID 1030 with a PostgreSQL container on an internal network; a small unprivileged nginx container terminates TLS on the Artifactory service IP.

1. **Directories and secret** (7A shown; ownership via `podman unshare` maps container UIDs into the subuid range):

    ```
    # as svc-apps
    mkdir -p ~/artifactory/{var/etc,db,proxy/ssl,backups}
    podman unshare chown -R 1030:1030 ~/artifactory/var
    podman unshare chown -R 999:999 ~/artifactory/db
    openssl rand -base64 32 | tr -d '\n' | podman secret create artifactory_db_pw -
    ```
2. **`~/artifactory/var/etc/system.yaml`.** For Podman, JFrog requires the node ID and IP to be set explicitly:

    ```yaml
    shared:
      node:
        id: apps1-art1
        ip: 10.89.10.12
      database:
        type: postgresql
        driver: org.postgresql.Driver
        url: jdbc:postgresql://artifactory-db:5432/artifactory
        username: artifactory
    ```

    The password comes from the environment variable `JF_SHARED_DATABASE_PASSWORD` (secret below), not from the file.
3. **7A Podman rootless** – three Quadlet files:

    `artifactory-db.container`

    ```
    [Container]
    Image=docker.io/library/postgres@sha256:<digest>
    Pull=never
    ContainerName=artifactory-db
    Network=apps.network
    IP=10.89.10.11
    User=999:999
    Volume=%h/artifactory/db:/var/lib/postgresql/data
    Environment=POSTGRES_DB=artifactory POSTGRES_USER=artifactory
    Secret=artifactory_db_pw,type=env,target=POSTGRES_PASSWORD
    DropCapability=ALL
    NoNewPrivileges=true
    PodmanArgs=--memory=2g --pids-limit=512

    [Service]
    Restart=always

    [Install]
    WantedBy=default.target
    ```

    `artifactory.container`

    ```
    [Unit]
    Requires=artifactory-db.service
    After=artifactory-db.service

    [Container]
    Image=releases-docker.jfrog.io/jfrog/artifactory-oss@sha256:<digest>
    Pull=never
    ContainerName=artifactory
    Network=apps.network
    IP=10.89.10.12
    Volume=%h/artifactory/var:/var/opt/jfrog/artifactory
    Secret=artifactory_db_pw,type=env,target=JF_SHARED_DATABASE_PASSWORD
    DropCapability=ALL
    NoNewPrivileges=true
    PodmanArgs=--memory=6g --pids-limit=2048

    [Service]
    Restart=always
    TimeoutStartSec=600

    [Install]
    WantedBy=default.target
    ```

    `artifactory-proxy.container`

    ```
    [Unit]
    After=artifactory.service

    [Container]
    Image=docker.io/nginxinc/nginx-unprivileged@sha256:<digest>
    Pull=never
    ContainerName=artifactory-proxy
    Network=apps.network
    PublishPort=10.20.1.12:9443:8443
    Volume=%h/artifactory/proxy/nginx.conf:/etc/nginx/conf.d/default.conf:ro
    Volume=%h/artifactory/proxy/ssl:/etc/nginx/ssl:ro
    ReadOnly=true
    Tmpfs=/tmp
    DropCapability=ALL
    NoNewPrivileges=true
    PodmanArgs=--memory=256m --pids-limit=256

    [Service]
    Restart=always

    [Install]
    WantedBy=default.target
    ```
4. **`~/artifactory/proxy/nginx.conf`:**

    ```nginx
    server {
        listen 8443 ssl;
        server_name artifactory.intern.example.de;
        ssl_certificate     /etc/nginx/ssl/artifactory.intern.example.de.crt;
        ssl_certificate_key /etc/nginx/ssl/artifactory.intern.example.de.key;
        ssl_protocols TLSv1.2 TLSv1.3;
        client_max_body_size 0;
        proxy_read_timeout 900s;
        proxy_request_buffering off;
        location / {
            proxy_pass http://artifactory:8082;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-JFrog-Override-Base-Url https://artifactory.intern.example.de;
        }
    }
    ```

    Port 8082 is the router (web UI and APIs); neither 8081 nor 8082 is published to the host.
5. **7B / 7C Docker** – `compose.yaml` (secrets via a 0600 `.env` file next to it containing `DB_PW=<password>`):

    ```yaml
    services:
      artifactory-db:
        image: docker.io/library/postgres@sha256:<digest>
        user: "999:999"
        restart: unless-stopped
        environment:
          POSTGRES_DB: artifactory
          POSTGRES_USER: artifactory
          POSTGRES_PASSWORD: ${DB_PW}
        volumes: ["./db:/var/lib/postgresql/data"]
        cap_drop: [ALL]
        security_opt: ["no-new-privileges:true"]
        mem_limit: 2g
        networks: [apps]
      artifactory:
        image: releases-docker.jfrog.io/jfrog/artifactory-oss@sha256:<digest>
        restart: unless-stopped
        depends_on: [artifactory-db]
        environment:
          JF_SHARED_DATABASE_PASSWORD: ${DB_PW}
        volumes: ["./var:/var/opt/jfrog/artifactory"]
        cap_drop: [ALL]
        security_opt: ["no-new-privileges:true"]
        mem_limit: 6g
        networks: [apps]
      artifactory-proxy:
        image: docker.io/nginxinc/nginx-unprivileged@sha256:<digest>
        restart: unless-stopped
        depends_on: [artifactory]
        ports: ["10.20.1.12:443:8443"]     # 7C: "10.20.1.12:9443:8443"
        volumes:
          - ./proxy/nginx.conf:/etc/nginx/conf.d/default.conf:ro
          - ./proxy/ssl:/etc/nginx/ssl:ro
        read_only: true
        tmpfs: ["/tmp"]
        cap_drop: [ALL]
        security_opt: ["no-new-privileges:true"]
        mem_limit: 256m
        networks: [apps]
    networks:
      apps: {}
    ```

    With Docker, drop the `node.ip` line from `system.yaml` unless the documentation of your Artifactory version requires it there too.
6. **LDAP to FreeIPA:** Artifactory UI settings from the FreeIPA guide, step 12.
7. **Backups** (nightly, before the PBS job):

    ```
    podman exec artifactory-db pg_dump -U artifactory -Fc artifactory \
      > /srv/containers/svc-apps/artifactory/backups/db-$(date +%F).dump
    ```

    The filestore under `var/data/artifactory/filestore` is backed up with the VM; restore DB dump and filestore from the same night together.

## Step 11: Monitoring, logging and backup

Checkmk watches the host, the units and the certificates; application backups run before the PBS job so the VM backup contains consistent dumps.

1. **Checkmk agent** (package from the Checkmk server; port 6556 only from `10.10.0.60`). For Docker use the `mk_docker` agent plugin; for Podman, monitor the generated systemd units (`systemctl --user -M svc-apps@ list-units`) and check whether your Checkmk version offers Podman monitoring.
2. **Alert on:**

    | Condition | Check |
    | --- | --- |
    | Failed systemd unit (host or `svc-apps` user units) | systemd services check |
    | Container restart loop | unit restart counter / `mk_docker` |
    | Certificate expires in < 14 days or certmonger status not `MONITORING` | certificate check, `getcert list` |
    | `/srv/containers` > 80 % | filesystem check |
    | AIDE reported changes | log check on `dailyaidecheck` |
    | auditd backlog or lost events | `auditctl -s` (lost > 0) |
    | Repeated SSH or sudo failures | log check / central log server |
    | GitLab readiness, Artifactory ping | HTTP checks on `/-/readiness` and `/artifactory/api/system/ping` |
3. **Backup timing:** application backups at 01:00 (sections 9, 10), PBS VM backup at 02:00 with the QEMU guest agent freezing the file systems.

## Step 12: Acceptance

The host goes into production when every row below gives its expected result.

| Test | Expected result |
| --- | --- |
| OpenSCAP scan with the tailoring file | only the deviations from section 14 fail |
| `ssh breakglass@10.20.1.11` / `@10.20.1.12` | no host SSH on service IPs (GitLab SSH answers on .11) |
| `ssh 10.20.1.10` from outside the admin VLAN | timeout |
| `nmap -p- 10.20.1.10-12` from a client network | only 22 and 443 on .11, 443 on .12 |
| Rootless variants: `ps -o user,pid,cmd -C conmon,pasta,rootlesskit` | processes run as `svc-apps`, not root |
| `podman top gitlab huser user` (7A) | host user is a subuid of `svc-apps` |
| `aa-status` | enforcing, no unexpected complain-mode profiles; no `DENIED` entries in `journalctl -k` during normal operation |
| Admin with passkey ticket: `sudo -i` | works without password |
| Same admin via SSH key without ticket: `sudo -i` | denied |
| `getcert resubmit -i <request id>` | new certificate, service reloaded, browser shows new expiry |
| Restore GitLab backup + secrets on a test VM | projects, users, CI variables present |
| Restore Artifactory DB dump + filestore on a test VM | artifacts downloadable |
| Reboot the host | all containers back without manual steps |
| `auditctl -s` after reboot | `enabled 2` (immutable) |

## Step 13: Operations

| Task | Interval | How |
| --- | --- | --- |
| OS updates | monthly; security automatically from `production` | Test host on `testing` first; reboot after kernel updates in a maintenance window; [`update-ubuntu/`](../update-ubuntu/README.md) (`10-mirror-snapshot.sh`, `20-ubuntu-host-update.sh`) |
| Container image updates | per vendor release, at least monthly for security fixes | New digest outside → transfer → test VM (PBS restore of apps1 into an isolated network) → production; follow GitLab's required upgrade stops |
| Certificates | automatic (certmonger) | Check alerts; `getcert list` |
| OpenSCAP rescan | monthly and after major changes | Tailored scan, compare with last report |
| AIDE | daily (timer) | Review changes, update database after planned changes (`aide --update`) |
| Access review | quarterly | HBAC rules, sudo rules or local sudoers, members of `admins`/`svc-ansible`, SSH keys in FreeIPA |
| Restore tests | quarterly | GitLab and Artifactory on a test VM |

**Emergencies**

- *Host compromised or broken:* isolate the VM (Proxmox firewall), keep a snapshot for analysis, rebuild from the autoinstall file, restore application backups, rotate all secrets (DB password, GitLab runner tokens, LDAP bind passwords).
- *FreeIPA down:* services keep running (local `svc-apps`); log in with `breakglass` via SSH key or console.
- *Certificate expired:* `getcert list` shows the reason; fix FreeIPA reachability, then `getcert resubmit`.

## Deliberate deviations and open items

The services require a few deviations from CIS Level 2; each one is listed with its compensation and belongs to the acceptance.

| CIS control (paraphrased) | Reason | Compensation |
| --- | --- | --- |
| Use ufw as host firewall | One firewall framework (nftables) is required; ufw would conflict with container rules | nftables with default drop inbound and outbound |
| Disable GSSAPI authentication for SSH (if in the profile) | Kerberos single sign-on with passkey-issued tickets | Tickets max. 10 h, SSH only on admin IP from the admin VLAN |
| IP forwarding off (variant 7B only) | Docker rootful routes container traffic | `DOCKER-USER` rules, ports bound to service IPs, `icc=false` |
| User namespaces restricted (rootless variants) | Rootless containers need user namespaces | Only the Podman/rootlesskit profile may create them; `restrict_unprivileged_unconfined=1` |
| `noexec` on all data mounts | Container layers on `/srv/containers` contain executables | `nodev,nosuid` kept, AIDE excludes it, containers run unprivileged |
| Members of the `docker` group (variant 7B) | Group equals root | Group kept empty; admins use sudo |
| PostgreSQL co-located with Artifactory | No separate database server chosen | DB not published to the host, own volume, nightly dumps; JFrog recommends an external database for production |

**To verify during the first build**

- [ ] Which scap-security-guide release offers a CIS Level 2 profile for Ubuntu 26.04, and the exact rule IDs for the tailoring file (step 5).
- [ ] Autoinstall storage syntax and mount options on the 26.04 installer (step 3).
- [ ] Package name and path of the classic sudo (`/usr/bin/sudo.ws`) on 26.04, and whether `pam_sss_gss` works with sudo-rs in variant B (step 6).
- [ ] Whether Ubuntu 26.04 ships an AppArmor profile with `userns` for Podman; otherwise the profile from 7A.
- [ ] Whether `ssh.socket` must be disabled or whether the systemd generator honours `ListenAddress` (step 4).
- [ ] faillock PAM profile availability on 26.04 (step 4).
- [ ] GitLab image behaviour with `nosuid` on `/srv/containers` and with `no-new-privileges`.
- [ ] Artifactory: supported PostgreSQL major version for the chosen Artifactory release, and whether `node.ip` is needed for Docker.
- [ ] Rootlesskit port driver that preserves client source IPs (7C).
- [ ] Image signatures/digests published by GitLab and JFrog for verification beyond checksums.

## Sources

- [Ubuntu 26.04 LTS release notes](https://documentation.ubuntu.com/release-notes/26.04/index.html)
- [Ubuntu 26.04 LTS support lifespan](https://documentation.ubuntu.com/release-notes/26.04/)
- [Ubuntu blog: What's new in security for Ubuntu 26.04 LTS](https://ubuntu.com/blog/ubuntu-26-04-lts-security-updates)
- [Canonical: Ubuntu 26.04 LTS release announcement](https://canonical.com/blog/canonical-releases-ubuntu-26-04-lts-resolute-raccoon)
- [NIST NCP: US Government Configuration Baseline for Ubuntu 26.04 LTS](https://ncp.nist.gov/checklist/1363)
- [Launchpad bug 2130433: sudo-rs breaks SSSD centralized sudo rules](https://lists.snapcraft.io/archives/foundations-bugs/2025-November/543581.html)
- [Ubuntu Discourse: Understanding AppArmor user namespace restriction](https://discourse.ubuntu.com/t/understanding-apparmor-user-namespace-restriction/58007)
- [Docker docs: Rootless mode troubleshooting (Ubuntu AppArmor)](https://docs.docker.com/engine/security/rootless/troubleshoot/)
- [GitLab docs: Install GitLab in a Docker container](https://docs.gitlab.com/install/docker/installation)
- [GitLab docs: Troubleshooting GitLab in Docker (/dev/shm)](https://docs.gitlab.com/install/docker/troubleshooting)
- [JFrog: Install Artifactory using Docker](https://jfrog.com/help/r/jfrog-installation-setup-documentation/install-artifactory-using-docker)
- [JFrog: Key facts about JFrog Platform installation](https://docs.jfrog.com/installation/docs/key-facts-for-ai-models)
- [JFrog: Artifactory Docker quick start (UID 1030)](https://jfrog.com/help/r/artifactory-docker-quick-start-guide)
