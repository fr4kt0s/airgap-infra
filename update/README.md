# Updating FreeIPA in the air-gapped network

Six steps. The scripts cover steps 3, 4 and 6. Belongs to the [FreeIPA rollout guide](../docs/freeipa-airgap-rollout-en.md).

## Prerequisites

- At least **two FreeIPA replicas** (Rocky Linux 9), so one is always running during the update.
- A **test IPA** (e.g. a clone of a replica in an isolated network, or a separate test domain).
- An **internal repository server** with a web server (nginx/Apache) that serves `$WEBROOT`.
- An internal **time source** (NTP from GPS/DCF77), chrony on all IPA servers.
- On the IPA servers: `ipa-healthcheck` and `dnf-utils` (for `needs-restarting`).

## 1. Outside: mirror the Rocky repositories

On the internet side, maintain a Rocky mirror of BaseOS and AppStream, e.g. in
MirrorHub as an rsync or wget repository (source: an official Rocky mirror,
paths `9/BaseOS/x86_64/os/` and `9/AppStream/x86_64/os/`).

Without MirrorHub this also works:

```sh
dnf reposync --repoid=baseos --repoid=appstream --download-metadata --gpgcheck -p /mirror/rocky/9
```

## 2. Transfer

Export over the transfer medium following your transfer process, import on the
internal side into `$MIRROR` (the importer checks hashes and the signature of the export).

## 3. Create and verify a snapshot (repository server)

```sh
./10-repo-snapshot.sh create      # freezes the state, verifies all RPM signatures, testing -> new snapshot
./10-repo-snapshot.sh list
```

Settings via environment variables at the top of the script (`MIRROR`, `WEBROOT`, `GPGKEYS`,
`RELEASES`, `KEEP`). The Rocky key must be present on the internal side; check its
fingerprint once against the Rocky website before it goes through the transfer.

## 4. Test

On the test IPA:

```sh
echo testing > /etc/dnf/vars/repochannel
./20-ipa-update.sh --check
./20-ipa-update.sh --reboot
```

Then by hand: `kinit admin`, SSH login of a test user on an Ubuntu client,
`sudo -l`, web UI login, `ipa-healthcheck --failures-only`.

## 5. Promote (repository server)

```sh
./10-repo-snapshot.sh promote     # production -> testing's snapshot
```

## 6. Update production – replicas one after another

Once on every server: copy `intern-rocky.repo` to `/etc/yum.repos.d/`,
`echo production > /etc/dnf/vars/repochannel`, disable the original repositories.

Then per replica:

```sh
./20-ipa-update.sh --check
./20-ipa-update.sh --reboot
# after the reboot:
ipactl status && ipa-healthcheck --failures-only
```

Update the next replica only when the current one runs cleanly (healthcheck clean,
replication OK). Update the server with the *CA renewal master* role
(`ipa config-show | grep -i renewal`) last.

## Rollback

- **Repository:** `./10-repo-snapshot.sh rollback <older snapshot>` – stops further servers from getting the state.
- **Server:** `dnf history undo` is not reliable for IPA, because `ipa-server-upgrade`
  has already changed the data schema. Instead: revert the VM snapshot, `ipa-restore`
  from the backup, or rebuild the replica from the others
  (`ipa server-del`, reinstall, `ipa-replica-install`).

## Cadence

- Regularly once a month; security updates for IPA, Kerberos, 389-DS and OpenSSL promptly.
- Major version change (Rocky 9 → 10): no in-place upgrade. Set up a new replica on 10,
  move the roles, remove the old servers with `ipa server-del`.

## Ubuntu clients

Same principle with an internal APT mirror and channels, see [`update-ubuntu/`](../update-ubuntu/README.md);
`sssd` and `freeipa-client` come from the Ubuntu mirror.
