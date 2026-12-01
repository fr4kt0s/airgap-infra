# Jump host: unattended installation

Builds the Ubuntu autoinstall for a jump host from one configuration file. The result is a small seed ISO (`CIDATA`) that you attach next to the Ubuntu Server ISO; the installer then partitions, installs and hardens the host without questions. Design and reasoning: [jump host guide](../docs/jumphost-airgap-en.md), section [Unattended installation](../docs/jumphost-airgap-en.md#unattended-installation).

The jump host built this way is **self-contained**: local accounts with FIDO2 SSH keys, `/etc/hosts` for the targets, no FreeIPA, no DNS, no configuration management. The only service it needs is the internal APT mirror ([`update-ubuntu/`](../update-ubuntu/README.md)), because the installer and later updates take packages from there. Joining FreeIPA later (guide, step 4) is optional.

| File | Purpose |
| --- | --- |
| [`10-build-autoinstall.sh`](10-build-autoinstall.sh) | Checks the configuration, renders the files, packs them into `user-data` and builds `seed.iso` |
| [`jumphost.conf.example`](jumphost.conf.example) | Configuration: address, mirror, NTP, admin networks, targets, accounts, break-glass hash |
| [`rootfs/`](rootfs/) | Files installed on the host (sshd, nftables, sysctl, modules, auditd, sudo, journald, unattended-upgrades, AIDE first-boot unit). Placeholders `@...@` are filled by the build script |
| [`setup-in-target.sh`](setup-in-target.sh) | Runs once inside the installed system at the end of the installation: removes packages, creates accounts and keys, sets permissions, enables services |
| [`tests/run-tests.sh`](tests/run-tests.sh) | Offline tests (run in CI) |

## Requirements

On the admin workstation that builds the seed:

- `bash`, `coreutils`, `tar`, `gzip`, `openssl` (or `mkpasswd`) for the password hashes
- one of `cloud-localds` (package `cloud-image-utils`), `xorriso` or `genisoimage` for `seed.iso`
- a FIDO2 security key per person (two recommended: primary and spare)

Inside the air gap:

- the Ubuntu Server 26.04 ISO, verified outside with `SHA256SUMS` and its GPG signature (Ubuntu guide, step 3)
- the internal mirror with the `production` channel

## Build

1. **Configuration.** Copy the example; files ending in `.local.conf` are ignored by Git:

    ```sh
    cd jumphost
    cp jumphost.conf.example jump1.local.conf
    ```

    Adapt address, mirror, NTP servers, admin networks and targets. Every target is a fully qualified name with its IP and ports. The name goes into `/etc/hosts` and the sshd `PermitOpen` list, the IP and ports into the outbound nftables rules, so the two lists cannot drift apart.
2. **Password hashes** for the break-glass account and for each `jump-admins` account (needed for `sudo`). Generate them on the workstation; the clear-text password goes into the sealed envelope (guide, step 12), never into a file:

    ```sh
    openssl passwd -6        # prompts twice, prints $6$...
    ```

    Put the hash in single quotes into `BREAKGLASS_HASH` and `USERS`. `jump-users` get `*` (no password; they only open tunnels).
3. **FIDO2 keys.** Each person creates a key on their own security key and hands over only the public part as `keys/<name>.pub` (one or more lines, primary and spare key):

    ```sh
    ssh-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:jump -C "admin1 primary"
    ```

    The build refuses anything that is not an `sk-` key, so a plain software key cannot slip in.
4. **Build:**

    ```sh
    ./10-build-autoinstall.sh -c jump1.local.conf
    ```

    Output in `out/jump1/`: `user-data`, `meta-data`, `seed.iso`, `SHA256SUMS`. `user-data` contains the password hashes: keep the folder on the workstation only, and delete it after the installation.

## Install

1. Upload `seed.iso` and the Ubuntu ISO to Proxmox storage, create the VM as in guide step 2 (with `--serial0 socket`), and attach `seed.iso` as a second CD-ROM:

    ```sh
    qm set 150 --ide3 cephfs:iso/jump1-seed.iso,media=cdrom
    ```

2. Boot from the Ubuntu ISO. The installer finds the `CIDATA` volume and starts the automatic installation. If it asks whether to continue with the autoinstall, confirm at the console: that confirmation protects against wiping a disk by accident and is wanted here.
3. The VM powers off when it is done (`shutdown: poweroff`). Detach both ISOs, set the boot order to the disk, start the VM. On the first boot `jumphost-firstboot.service` creates the AIDE baseline.
4. Run the acceptance tests of the guide (step 10) and the OpenSCAP scan (step 9).

## What the installation does

- **Disk:** GPT, EFI, `/boot`, LVM with separate `/home`, `/tmp`, `/var`, `/var/tmp`, `/var/log`, `/var/log/audit` and the CIS mount options (guide step 3).
- **Packages:** Ubuntu Server minimal, plus `openssh-server`, `nftables`, `auditd`, `aide`, `apparmor-utils`, `chrony`, `rsyslog`, `libpam-pwquality`, `unattended-upgrades`, `qemu-guest-agent`. Security updates during installation. Removed: `snapd`, `ufw`, `cloud-init`, compilers, `git`, `curl`, `wget`, network tools.
- **SSH:** FIDO2 keys with PIN only, keys in `/etc/ssh/authorized_keys/<user>` (root-owned, users cannot add keys), local forwarding to the `PermitOpen` list only, no shell for `jump-users`.
- **Firewall:** nftables, inbound SSH from the admin networks only, outbound only to mirror, NTP, log server and the targets; each connection to a target is logged with the user's UID.
- **Accounts:** `breakglass` (installer identity, console and serial console only, sudo; serial login prompt on `ttyS0` for `qm terminal`, see guide step 12), `jump-admins` (shell, sudo with password), `jump-users` (tunnels only, shell `/usr/sbin/nologin`). `root` stays locked.
- **Logging and integrity:** auditd rules immutable until reboot, journald persistent and forwarded to rsyslog (remote if `LOG_SERVER` is set), AIDE baseline on first boot with the daily timer, sudo only with password.
- **Kernel:** the sysctl and module settings of the Ubuntu guide, no IP forwarding, IPv6 off, no container modules.

## Tested

`tests/run-tests.sh` runs in CI on every push and pull request. It builds the example configuration and checks the `user-data` against Subiquity's autoinstall JSON schema (pinned commit), the nftables rule set with `nft -c`, the sshd configuration with `sshd -t` (OpenSSH of the CI runner), the payload contents and that wrong input is rejected. Not yet done: an installation on a real Proxmox VM with the 26.04 ISO; `setup-in-target.sh` has only been syntax-checked. Run the acceptance tests of the guide after the first installation.
