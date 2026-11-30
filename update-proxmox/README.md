# Updating Proxmox VE / PBS in an air-gapped network

Updates reach the cluster in five stages: mirror outside, transfer, verified snapshot inside, one node on `testing`, then all others one by one from `production`. Belongs to the [Proxmox rollout guide](../docs/proxmox-airgap-rollout-en.md) (German: [Einführung](../docs/proxmox-einfuehrung-airgap.md)).

| File | Runs on | Purpose |
| --- | --- | --- |
| [`mirrors.conf`](mirrors.conf) | internal mirror | Mirror IDs, suites and the keyring that signs each one |
| [`10-mirror-snapshot.sh`](10-mirror-snapshot.sh) | internal mirror | Verifies the imported repositories (InRelease signature, index hashes, optionally every `.deb`), freezes them as a dated snapshot, switches the channels `testing` / `production`. Also used for the Ubuntu / Docker CE mirrors by [`update-ubuntu/`](../update-ubuntu/README.md) |
| [`20-pve-node-update.sh`](20-pve-node-update.sh) | each PVE node | Pre-checks, HA maintenance mode, Ceph `noout`, `apt-get dist-upgrade`, reboot with automatic continuation, wait for quorum and Ceph, leave maintenance |

## Prerequisites

- Internal mirror server with nginx serving `/srv/www/repo/` as `http://repo.intern.example.de/`, packages `gpgv`, `xz-utils`, `rsync` (optional, saves space with hard links), and the keyrings `debian-archive-keyring` and `proxmox-archive-keyring`. Check the keyrings' fingerprints once against the Debian and Proxmox websites before they cross the air gap.
- Nodes use the deb822 sources from step 2 of the guide. The channel is the first path element: `http://repo.intern.example.de/production/<mirror-id>`. `pve1` points at `testing`, all other nodes and `pbs1` at `production`.

## 1. Outside: mirror

On the internet-side mirror VM (proxmox-offline-mirror):

```sh
for m in debian-trixie debian-trixie-updates debian-trixie-security \
         pve-trixie-no-subscription pbs-trixie-no-subscription ceph-tentacle-trixie; do
    proxmox-offline-mirror mirror snapshot create "$m"
done
proxmox-offline-mirror medium sync airgap
```

## 2. Transfer

Medium through your transfer process (malware scan, log, four-eyes). Inside, copy the newest snapshot of every mirror so that each mirror ends up as `$INCOMING/<mirror-id>/{dists,pool}` (default `INCOMING=/srv/mirror-incoming`).

## 3. Inside: snapshot and verify

```sh
./10-mirror-snapshot.sh create --deep     # verify, freeze, testing -> new snapshot
./10-mirror-snapshot.sh list
```

Nothing unverified becomes a snapshot: a bad signature, a changed index or (with `--deep`) a changed package aborts the run. `--deep` reads every package once; skip it only if the transfer itself is integrity-checked.

## 4. Test on pve1

```sh
./20-pve-node-update.sh --check           # what would change
./20-pve-node-update.sh --reboot          # update; reboots if needed and finishes after boot
```

Leave `pve1` on the new state for a few days (backups, migrations, guest behaviour).

## 5. Promote and roll out

```sh
./10-mirror-snapshot.sh promote           # on the mirror: production -> state of testing
```

Then on `pve2`, then `pve3`, one at a time:

```sh
./20-pve-node-update.sh --check
./20-pve-node-update.sh --reboot          # add --migrate-to pve1 if non-HA guests run on the node
```

Start the next node only after the previous one reports "Done" and Ceph is `HEALTH_OK`.

**PBS:** no cluster logic needed. Make sure no backup, verify or sync job is running (`proxmox-backup-manager task list`), then `apt update && apt full-upgrade`, reboot if a new kernel was installed, and check `systemctl status proxmox-backup-proxy`.

## What the node script does

1. **Pre-checks:** root, cluster quorate, all nodes online, corosync links connected, Ceph `HEALTH_OK` (`HEALTH_WARN` only with `--force`), no active tasks on the node, mirror reachable, list of pending packages, running guests not managed by HA.
2. **Empty the node:** `ha-manager crm-command node-maintenance enable`, wait until no HA resource is left (default up to 30 min), migrate non-HA guests with `--migrate-to NODE` (VMs online, containers with restart), otherwise abort.
3. **Update:** `ceph osd set noout`, `apt-get dist-upgrade` with existing config files kept.
4. **Reboot** if a newer kernel is installed or `/run/reboot-required` exists. With `--reboot` the script installs a one-shot systemd unit, reboots, and the unit runs `--resume`. Without `--reboot` it stops and tells you to reboot and run `--resume` yourself; the node stays in maintenance mode with `noout` set.
5. **Finish:** wait for quorum, wait until all OSDs are up and in, `ceph osd unset noout`, wait for `HEALTH_OK`, disable maintenance mode, show `pveversion`.

State lives in `/var/lib/pve-airgap-update/state`; a second run refuses to start while it exists. Logs: `/var/log/pve-airgap-update/`.

## Rollback

- **Mirror:** `./10-mirror-snapshot.sh rollback <older snapshot>` stops further nodes from getting a bad state.
- **Node:** APT has no reliable downgrade for a whole update. Boot the previous kernel from the boot menu (`proxmox-boot-tool kernel pin <version>` makes it permanent), downgrade single packages from the older snapshot if needed, or reinstall the node from its answer file and rejoin (guide, step 13).

## Cadence

- Monthly regular updates; security updates for kernel, QEMU, OpenSSL, OpenSSH promptly.
- Major upgrades (e.g. 9 → 10) never with these scripts alone: follow the official upgrade guide and checker script, one node at a time, Ceph upgrade where required.

## Tested

- `10-mirror-snapshot.sh`: tested against a mock repository signed with a temporary GPG key (create, promote, rollback, list, `--deep`; detection of a bad signature, a changed index file and a changed package).
- `20-pve-node-update.sh`: tested with stub commands for `pvecm`, `pvesh`, `ha-manager`, `ceph`, `qm`, `pct`, `apt-get`, `systemctl` (check mode, run without reboot, non-HA guests with and without `--migrate-to`, active task, reboot with resume unit, refused second run, no updates). Not yet run on a real Proxmox cluster: test on a lab cluster or start with `--check`.
