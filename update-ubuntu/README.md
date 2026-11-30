# Updating Ubuntu 26.04 hosts in an air-gapped network

Updates reach the Ubuntu hosts in five stages: mirror outside, transfer, verified snapshot inside, test host on `testing`, then the production hosts from `production`. Belongs to the [Ubuntu hardening guide](../docs/ubuntu-hardening-en.md) (step 4, item 1 and 14; step 13).

| File | Runs on | Purpose |
| --- | --- | --- |
| [`mirrors.conf`](mirrors.conf) | internal mirror | Mirror IDs (`ubuntu`, `docker-ce`), suites and the keyring that signs each one |
| [`10-mirror-snapshot.sh`](10-mirror-snapshot.sh) | internal mirror | Verifies the imported repositories (InRelease signature, index hashes, optionally every `.deb`), freezes them as a dated snapshot, switches the channels `testing` / `production`. Wrapper around [`update-proxmox/10-mirror-snapshot.sh`](../update-proxmox/10-mirror-snapshot.sh) with its own web root |
| [`20-ubuntu-host-update.sh`](20-ubuntu-host-update.sh) | each Ubuntu host | Pre-checks, optional pre-hook (application backup), `apt-get dist-upgrade`, optional hold on the container runtime, reboot with automatic post-checks, channel switch |

## Prerequisites

- **Internal mirror server** (the same `repo.intern.example.de` as for Proxmox) with `gpgv`, `xz-utils`, `rsync` (optional, saves space with hard links) and the copy of `update-proxmox/` next to `update-ubuntu/` (the wrapper calls it).
- **Keyrings** on the mirror server:
  - `/usr/share/keyrings/ubuntu-archive-keyring.gpg` from the `ubuntu-keyring` package (on a Debian mirror server: copy it from an Ubuntu system or the package).
  - `/usr/share/keyrings/docker-archive-keyring.gpg`: outside, `curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor > docker-archive-keyring.gpg`, check `gpg --show-keys docker-archive-keyring.gpg` shows the fingerprint `9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88` as published on docs.docker.com, then transfer.
- **Own web root** `/srv/www/repo-ubuntu`, so Ubuntu and Proxmox snapshots and channels move independently while the URLs stay `http://repo.intern.example.de/<channel>/<mirror-id>/` as in the guide. nginx, inside the existing `server` block:

    ```nginx
    location ~ ^/(testing|production)/(ubuntu|docker-ce)/ {
        root /srv/www/repo-ubuntu;
        autoindex off;
    }
    ```

## 1. Outside: mirror

On the internet-side mirror VM with `debmirror` (it verifies the Release signatures while it downloads). One tree per mirror-id:

```sh
debmirror --host=archive.ubuntu.com --root=ubuntu --method=http \
    --dist=resolute,resolute-updates,resolute-security \
    --section=main,restricted,universe --arch=amd64 --nosource --i18n \
    --rsync-extra=none --diff=none \
    --keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg \
    /mirror/ubuntu

debmirror --host=download.docker.com --root=linux/ubuntu --method=https \
    --dist=resolute --section=stable --arch=amd64 --nosource \
    --rsync-extra=none --diff=none \
    --keyring=/usr/share/keyrings/docker-archive-keyring.gpg \
    /mirror/docker-ce
```

`universe` is large (several hundred GB with all pockets). If you only need a few universe packages, mirror `main restricted` and bring the rest as single packages, or accept the size once and let `rsync` hard links keep later snapshots small. The `security` pocket comes from the same archive, so the autoinstall `security` URI and the deb822 sources both use `.../ubuntu`.

## 2. Transfer

Medium through your transfer process (malware scan, log, four-eyes). Inside, copy the trees so that each mirror ends up as `$INCOMING/<mirror-id>/{dists,pool}` (default `INCOMING=/srv/mirror-incoming-ubuntu`):

```sh
rsync -a --delete /media/transfer/ubuntu/    /srv/mirror-incoming-ubuntu/ubuntu/
rsync -a --delete /media/transfer/docker-ce/ /srv/mirror-incoming-ubuntu/docker-ce/
```

## 3. Inside: snapshot and verify

```sh
./10-mirror-snapshot.sh create --deep     # verify, freeze, testing -> new snapshot
./10-mirror-snapshot.sh list
```

Nothing unverified becomes a snapshot: a bad signature, a changed index or (with `--deep`) a changed package aborts the run. `--deep` reads every package once and takes a while on a full Ubuntu mirror; skip it only if the transfer itself is integrity-checked. Docker CE publishes only `Packages` / `Packages.gz` indexes; the deep check reads those too.

## 4. Host APT sources

`/etc/apt/sources.list.d/ubuntu.sources` as in step 4 of the guide. For Docker CE (variants 7B with Docker CE, and 7C) add `/etc/apt/sources.list.d/docker-ce.sources`:

```
Types: deb
URIs: http://repo.intern.example.de/production/docker-ce
Suites: resolute
Components: stable
Architectures: amd64
Signed-By: /usr/share/keyrings/docker-archive-keyring.gpg
```

The keyring goes to the host the same way it reached the mirror server. The test host uses `testing` in both files:

```sh
./20-ubuntu-host-update.sh --set-channel testing     # rewrites the channel in every internal source, keeps a .bak
```

The script refuses to run when sources point outside the internal mirror or when the files mix channels.

## 5. Test

The test host is a PBS restore of `apps1` in an isolated network (guide, step 13), switched to `testing`:

```sh
./20-ubuntu-host-update.sh --check        # what would change, runtime packages flagged
./20-ubuntu-host-update.sh --reboot       # update; reboots if needed and runs the post-checks after boot
```

Then by hand: GitLab and Artifactory log-in, a `git clone`, an artifact download, `getcert list`. Leave it for a few days if the update touched the kernel or the container runtime.

## 6. Promote and roll out

```sh
./10-mirror-snapshot.sh promote           # on the mirror: production -> state of testing
```

From then on unattended-upgrades on the production hosts picks up the security pocket of the new snapshot on its own (guide, step 4, item 14). The rest arrives in the monthly maintenance window, one host at a time. Take a Proxmox snapshot of the VM first (`qm snapshot <vmid> pre-update`); the guide allows a snapshot rollback for this VM.

```sh
PRE_HOOK=/usr/local/sbin/apps-backup ./20-ubuntu-host-update.sh --reboot
```

`PRE_HOOK` is optional: any executable that must succeed before packages change, for example the nightly GitLab and Artifactory backup from steps 9 and 10. Delete the Proxmox snapshot once the host has run cleanly for a day.

## What the host script does

1. **Pre-checks:** root, Ubuntu, every APT source on `REPO_URL`, one channel only (`--force` accepts mixed channels), `dpkg --audit` clean, free space on `/`, `/var` (1 GB) and `/boot` (150 MB), no failed system units or failed units of `svc-apps` (`--force` continues).
2. **Pending updates:** `apt-get update`, simulated `dist-upgrade`, lists the packages and flags container runtime packages (Podman, crun, Docker, containerd and friends), because updating them restarts the containers. Stops here with `--check`.
3. **Pre-hook:** runs `PRE_HOOK` if set; a failure aborts before anything changes.
4. **Update:** `apt-get dist-upgrade` with existing config files kept and a 10-minute wait for the dpkg lock (unattended-upgrades). `--keep-runtime` holds the installed runtime packages for this run only and releases the hold afterwards; packages you held yourself stay held.
5. **Reboot** if `/run/reboot-required` exists or a newer kernel is installed. With `--reboot` the script installs a one-shot systemd unit, reboots, and the unit runs `--resume`. Without `--reboot` it tells you to reboot and run `--resume` yourself.
6. **Post-checks:** waits until boot has finished, no failed system or `svc-apps` units, no exited or restarting Docker containers (rootful), `auditctl -s` shows `enabled 2` if your rules set it, no reboot still pending.

Settings via environment: `REPO_URL`, `SVC_USER`, `PRE_HOOK`, `MIN_FREE_MB`, `MIN_FREE_BOOT_MB`, `BOOT_TIMEOUT`, `RUNTIME_PKGS`. State lives in `/var/lib/ubuntu-airgap-update/state`; a second run refuses to start while it exists. Logs: `/var/log/ubuntu-airgap-update/`.

## Rollback

- **Mirror:** `./10-mirror-snapshot.sh rollback <older snapshot>` stops further hosts (and unattended-upgrades) from getting a bad state.
- **Host:** roll back the Proxmox snapshot taken before the update, or boot the previous kernel from the GRUB menu, or downgrade single packages from the older snapshot (`apt install pkg=<version>` after pointing the sources at it).

## Cadence

- Monthly regular updates; security updates arrive automatically once promoted, so promote security fixes promptly after a short test.
- Release upgrades (26.04 to the next LTS) never with these scripts: new suites in `mirrors.conf`, a fresh test host, `do-release-upgrade` by hand.

## Tested

- `10-mirror-snapshot.sh`: tested against mock `ubuntu` (three suites, `Packages.xz`) and `docker-ce` (`Packages.gz` only) repositories signed with a temporary GPG key: `create --deep`, `promote`, `list`, detection of a changed package in the Docker CE tree and of a bad InRelease signature.
- `20-ubuntu-host-update.sh`: tested with stub commands for `apt-get`, `apt-mark`, `dpkg`, `dpkg-query`, `systemctl` (check mode, update with and without `--keep-runtime`, already held packages, channel switch, mixed channels, foreign source, failed unit, no updates, reboot with resume unit, refused second run, resume). Not yet run on a real Ubuntu 26.04 host or against the real archive: start with `--check` on the test host. Whether Docker already publishes a `resolute` suite is to be checked when the mirror is set up.
