# Network device configuration backup with Oxidized in the air-gapped network

As of: 2026-11-30 · Tooling: [`oxidized/`](../oxidized/) · Related: [Ubuntu hardening guide](ubuntu-hardening-en.md) (base for the VM), [FreeIPA guide](freeipa-airgap-rollout-en.md), [OpenSCAP tutorial](openscap-airgap-tutorial-en.md) (same idea for servers)

Oxidized logs in to switches and firewalls over SSH, fetches their configuration and stores every change as a git commit. This guide sets it up on a dedicated, hardened Ubuntu VM, pushes the history to GitLab, checks every configuration against a rule set, and reports backups and findings to Checkmk.

## Decisions taken

| Topic | Decision | Day-to-day consequence |
| --- | --- | --- |
| Host | Own VM `netbackup1` (Ubuntu 26.04, hardened like `apps1`) | The keys to every network device are not on the GitLab/Artifactory host; a GitLab compromise does not reach the network devices |
| Runtime | Rootless Podman with Quadlet (variant 7A of the Ubuntu guide) | A container breakout lands in the unprivileged user `svc-netbackup` |
| Device login | One SSH key, no passwords; host keys verified (`secure: true`) | New devices need their host key added before the first backup |
| Secrets in backups | Kept (`remove_secret: false`) | Backups can be restored 1:1; the GitLab project is restricted to network admins |
| Web UI | Bound to `127.0.0.1` only, reached through an SSH tunnel | No extra login layer to run; no web UI exposed to the network |
| History | Local git repository, pushed to GitLab on every change | Diffs and review in GitLab; the local repository keeps working when GitLab is down |
| Compliance | Rule file in YAML, checked hourly on the VM, optional in GitLab CI | Findings show up in Checkmk with node and rule, never with configuration text |

**Example values**

| Item | Value |
| --- | --- |
| Backup host | `netbackup1.intern.example.de`, `10.20.1.20` |
| Network management VLAN | `10.30.0.0/24` (switches `10.30.0.1`–`.99`, firewall `10.30.0.254`) |
| Devices | `sw-core1`, `sw-core2` (Cisco IOS-XE), `sw-acc1` (Cisco IOS), `fw1` (OPNsense) |
| GitLab | `gitlab.intern.example.de` (`10.20.1.11`), project `netops/network-configs` |
| Admin VLAN / Checkmk | `10.10.0.0/24` / `10.10.0.60` |
| Service user | `svc-netbackup`, home `/srv/containers/svc-netbackup` |

## How it works

```
devices (10.30.0.0/24) --SSH, key--> Oxidized (container on netbackup1)
                                        |  commit on change (local git)
                                        |--> push to GitLab netops/network-configs (deploy key)
                                        |--> web UI / API on 127.0.0.1:8888
oxidized-check.timer (hourly): export HEAD -> check-configs.py + rules -> /var/lib/oxidized-check
Checkmk agent: oxidized_status -> "Oxidized backups", "Network config compliance", "Network config check"
```

Oxidized only reads. It never changes a device; restores are done by hand (step 11).

## Step 1: Planning

**Ports**

| Port | Proto | From | To | Purpose |
| --- | --- | --- | --- | --- |
| 22 | TCP | admin VLAN | `netbackup1` | SSH for admins and the tunnel to the web UI |
| 6556 | TCP | Checkmk | `netbackup1` | Checkmk agent |
| 22 | TCP | `netbackup1` | management VLAN | Oxidized logs in to devices |
| 22 | TCP | `netbackup1` | `10.20.1.11` | Push to GitLab (Git over SSH) |

Plus the standard outbound rules of the Ubuntu guide (FreeIPA, repository mirror, log server, NTP).

**Accounts**

| Account | Where | Rights |
| --- | --- | --- |
| `oxidized` | every network device | Enough to read the full configuration (step 3); SSH key only |
| Deploy key `oxidized@netbackup1` | GitLab project `netops/network-configs` | Write access to that project only |
| `svc-netbackup` | `netbackup1` | Runs the container and the rule check; no login shell |

**Network ACLs:** allow SSH to the devices' management addresses only from the admin VLAN and `10.20.1.20`.

## Step 2: Create and harden the VM

Follow the [Ubuntu hardening guide](ubuntu-hardening-en.md) steps 2 to 8 with these changes:

- Name and address `netbackup1` / `10.20.1.20`, 2 vCPU, 4 GB RAM, 40 GB system disk; a second disk for `/srv/containers` is optional (a few hundred MB per year of configuration history).
- Container runtime: only variant **7A Podman rootless**, with the service user `svc-netbackup` instead of `svc-apps`:

    ```
    useradd --system --create-home --home-dir /srv/containers/svc-netbackup --shell /usr/sbin/nologin svc-netbackup
    usermod --add-subuids 300000-365535 --add-subgids 300000-365535 svc-netbackup
    loginctl enable-linger svc-netbackup
    ```
- No GitLab or Artifactory sections, no service IPs, no `nat` table.
- nftables: replace the service rules in the `input` chain and add the outbound rules:

    ```
    define NETMGMT = 10.30.0.0/24
    define GITLAB  = 10.20.1.11
    # input
            ip saddr $ADMIN ip daddr 10.20.1.20 tcp dport 22 accept
            ip saddr $CHECKMK ip daddr 10.20.1.20 tcp dport 6556 accept
    # output
            ip daddr $NETMGMT tcp dport 22 accept
            ip daddr $GITLAB tcp dport 22 accept
    ```
- Tailoring: use the role `ubuntu-app` from [`tailoring/`](../tailoring/README.md) as a starting point.

Running Oxidized on `apps1` instead also works, but puts the device keys next to GitLab. If you do so, push to GitLab through its published port (`2222`), and test that the rootless container can reach the host's own service address: with Podman's default `pasta` network, a container cannot reach services on the host's own IP address without extra options.

## Step 3: Prepare the network devices

**Cisco IOS / IOS-XE**

1. Generate the device key on an admin workstation (not on `netbackup1`), keep the private key for step 6:

    ```
    ssh-keygen -t rsa -b 4096 -C oxidized@netbackup1 -f oxidized-device
    ```
    RSA works on all IOS-XE releases; use Ed25519 instead if every device supports it for user keys.
2. On each device:

    ```
    username oxidized privilege 15 algorithm-type scrypt secret <long random, kept in the password safe>
    ip ssh pubkey-chain
     username oxidized
      key-string
       <public key, in lines of at most 72 characters>
      exit
    ip access-list standard MGMT
     permit 10.10.0.0 0.0.0.255
     permit host 10.20.1.20
    line vty 0 15
     access-class MGMT in
     transport input ssh
    ```
3. **Read-only access:** the full `show running-config` needs privilege 15 by default. Restrict the account instead with TACACS+/RADIUS command authorisation (allow `show`, `terminal length`, `terminal width`, `exit`) or a parser view, and confirm afterwards that the backup still contains the whole configuration. For Cisco Nexus, Cisco documents an RBAC role that allows exactly the commands Oxidized's NX-OS model runs.
4. Record the device's SSH host key fingerprint (`show ip ssh` / `show crypto key mypubkey rsa`) for step 6.

**OPNsense**

Oxidized's `opnsense` model reads `/conf/config.xml` over SSH, so the account needs a shell and read access to that file. Create a user `oxidized` in *System → Access → Users*, add the public key, allow shell access, and allow SSH from `10.20.1.20` only. Check on a test firewall which group membership your OPNsense version needs to read the file.

If you do not want an account with shell access on the firewall, use the OPNsense plugin **os-git-backup** instead: the firewall pushes every configuration change itself to a GitLab project with a deploy key. Then the rule check runs in GitLab CI for that project (step 8), and `fw1` is removed from `router.db`.

## Step 4: GitLab project and deploy key

1. Create the private project `netops/network-configs`. Members: network admins (Maintainer), auditors (Reporter) if needed. The configurations contain password hashes and keys: no wider access, no group inheritance from a broad group.
2. Generate the deploy key on the admin workstation:

    ```
    ssh-keygen -t ed25519 -C oxidized@netbackup1 -f oxidized-gitlab
    ```
3. Add `oxidized-gitlab.pub` as a deploy key with **write access** (*Settings → Repository → Deploy keys*). If `main` is protected, allow this deploy key to push to it.
4. Optional: protect the history (*Settings → Repository → Protected branches*: no force push).

Oxidized fetches and merges the remote branch before it pushes, so files you add in GitLab (e.g. `.gitlab-ci.yml`, step 8) stay.

## Step 5: Bring the image into the air gap

Outside, as in step 8 of the Ubuntu guide:

```
skopeo inspect docker://docker.io/oxidized/oxidized:<version> | grep -m1 Digest
skopeo copy docker://docker.io/oxidized/oxidized@sha256:<digest> \
    docker-archive:oxidized-<version>.tar:docker.io/oxidized/oxidized:<version>
sha256sum oxidized-<version>.tar > oxidized-<version>.tar.sha256
```

Inside, on `netbackup1` as `svc-netbackup`: `sha256sum -c`, then `podman load -i oxidized-<version>.tar`. Take a released version, not `latest`, and read the changelog before every update: model changes can change the stored output and produce one large diff.

## Step 6: Install Oxidized

Run as root unless noted; `S` stands for `/srv/containers/svc-netbackup`.

1. **Directories:**

    ```
    S=/srv/containers/svc-netbackup
    install -d -o svc-netbackup -g svc-netbackup -m 0750 $S/oxidized
    install -d -o svc-netbackup -g svc-netbackup -m 0755 $S/oxidized/config $S/oxidized/config/repo $S/oxidized/ssh
    ```
    `config` and `repo` stay readable for `svc-netbackup` after step 5, so the rule check can read them; they hold no private keys (those are Podman secrets), but the repository holds the device configurations, so `$S/oxidized` itself is `0750`.
2. **Configuration:** copy [`oxidized/config.example`](../oxidized/config.example) to `$S/oxidized/config/config` and [`router.db.example`](../oxidized/router.db.example) to `$S/oxidized/config/router.db`; adapt names, addresses and the GitLab URL. `router.db` has no credentials: name, IP, model (`ios`, `nxos`, `opnsense`, …) and group.
3. **Host keys of devices and GitLab** in `$S/oxidized/ssh/known_hosts`. Collect them with `ssh-keyscan` from `netbackup1` and compare each fingerprint with the one recorded on the device (step 3) or shown by GitLab (*Help → Instance configuration → SSH host keys*):

    ```
    ssh-keyscan -t rsa,ecdsa,ed25519 10.30.0.1 10.30.0.2 10.30.0.11 10.30.0.254 gitlab.intern.example.de \
        > /tmp/known_hosts.new
    ssh-keygen -lf /tmp/known_hosts.new          # compare, then:
    install -o svc-netbackup -g svc-netbackup -m 0644 /tmp/known_hosts.new $S/oxidized/ssh/known_hosts
    ```
4. **Keys as Podman secrets** (as `svc-netbackup`, e.g. via `machinectl shell svc-netbackup@`), then delete the copied private key files:

    ```
    podman secret create oxidized-device-key ./oxidized-device
    podman secret create oxidized-gitlab-key ./oxidized-gitlab
    cp oxidized-gitlab.pub ~/oxidized/ssh/id_gitlab.pub
    shred -u ./oxidized-device ./oxidized-gitlab
    ```
5. **Ownership inside the container:** Oxidized runs as UID 30000 in the container. Map the directories to it (as `svc-netbackup`):

    ```
    podman unshare chown -R 30000:30000 ~/oxidized/config ~/oxidized/ssh
    ```
    Files created by Oxidized are then owned by a subordinate UID on the host but stay readable for `svc-netbackup` (needed by the rule check).
6. **Quadlet unit:** copy [`oxidized/quadlet/oxidized.container`](../oxidized/quadlet/oxidized.container) to `~/.config/containers/systemd/` of `svc-netbackup`, put in the image digest, then as `svc-netbackup`:

    ```
    systemctl --user daemon-reload
    systemctl --user start oxidized
    journalctl --user -u oxidized -f
    ```

## Step 7: First backup and verification

1. **Logs:** the journal shows one line per device. Typical first errors: host key not in `known_hosts`, key not accepted (check `debug ip ssh` on the device), wrong model in `router.db`.
2. **Web UI** from an admin workstation through a tunnel:

    ```
    ssh -L 8888:127.0.0.1:8888 admin@netbackup1.intern.example.de
    # browser: http://127.0.0.1:8888/
    ```
    It lists the nodes with last status and time; per node you see the stored versions and diffs. `GET /node/next/<name>` (or the button) fetches a device immediately.
3. **Git history:**

    ```
    git -c safe.directory='*' --git-dir=$S/oxidized/config/repo/network.git log --stat -5
    ```
    and in GitLab: one commit per changed device, author Oxidized.
4. **Completeness:** compare a backup with `show running-config` on the device (line count, last lines). This catches a too restrictive account from step 3.
5. **Change test:** change the description of an unused interface on `sw-acc1`, fetch it immediately, and check that exactly one commit with a one-line diff appears.

## Step 8: Configuration compliance checks

[`oxidized/check-configs.py`](../oxidized/check-configs.py) checks each node's newest configuration against [`oxidized/rules/baseline.yaml`](../oxidized/rules/baseline.yaml): per rule a regex that must or must not appear, the Oxidized models it applies to, a severity and a reason. Findings name node, rule and line number, never configuration text, so secrets stay out of logs and monitoring.

1. **Rules:** start from `baseline.yaml` (AAA, SSH only, access-class on VTY lines, no reversible passwords, no SNMP communities, HTTP server off, NTP, remote logging, banner, session timeout; three OPNsense rules). Align it with the CIS benchmark or DISA STIG for your platforms; keep it in git and change it through merge requests.
2. **Accepted deviations** belong to the rule, with a reason, a ticket and an expiry date:

    ```yaml
    except:
      - node: sw-lab1
        reason: Lab switch, telnet needed for the legacy console server until migration
        ticket: NET-142
        review_by: 2027-03-31
    ```
    After `review_by` the finding counts again.
3. **Install the check** on `netbackup1`:

    ```
    install -d /usr/local/share/oxidized-check/rules
    install -m 0755 oxidized/check-configs.py /usr/local/share/oxidized-check/
    install -m 0644 oxidized/rules/baseline.yaml /usr/local/share/oxidized-check/rules/
    install -m 0755 oxidized/20-check-backups.sh /usr/local/sbin/oxidized-check
    install -m 0644 oxidized/systemd/oxidized-check.service oxidized/systemd/oxidized-check.timer /etc/systemd/system/
    apt install python3-yaml
    systemctl daemon-reload && systemctl enable --now oxidized-check.timer
    ```
4. **Run it by hand** once: `sudo -u svc-netbackup /usr/local/sbin/oxidized-check`. Exit code 0 means no findings, 1 warnings, 2 critical findings, 3 an error (also written to the Checkmk file).
5. **Optional GitLab CI:** with a GitLab Runner, [`oxidized/ci/gitlab-ci.yml.example`](../oxidized/ci/gitlab-ci.yml.example) runs the same check on every push, so findings appear next to the commit in GitLab. This is also where the check runs for firewalls backed up with os-git-backup.

## Step 9: Monitoring with Checkmk

Install the local check on `netbackup1`:

```
install -m 0755 oxidized/checkmk/oxidized_status /usr/lib/check_mk_agent/local/oxidized_status
```

| Service | OK | WARN | CRIT |
| --- | --- | --- | --- |
| Oxidized backups | all nodes backed up within 26 h | a node never backed up, or last run older than 26 h | a node's last backup failed, or the API is unreachable |
| Network config compliance | no unaccepted findings | warning findings or nodes without backup | critical findings, or the check failed |
| Network config check | last check ≤ 26 h ago | check older or result missing | – |

Thresholds can be changed with environment variables at the top of the script (`OX_STALE_H`, `OX_CHECK_MAX_H`). Add the services to the network team's notification rules.

## Step 10: Acceptance

| Test | Expected |
| --- | --- |
| `systemctl --user status oxidized` (as `svc-netbackup`) | active; container runs as UID 30000, not root |
| Web UI from the admin VLAN directly (`http://10.20.1.20:8888`) | no connection (bound to 127.0.0.1) |
| SSH from `netbackup1` to a device with a wrong host key in `known_hosts` | backup fails, *Oxidized backups* CRIT |
| Change on a test interface | one commit locally and in GitLab within the next run |
| Backup vs. `show running-config` | identical apart from lines Oxidized filters (timestamps, uptime) |
| `telnet` enabled on a test switch's VTY lines | *Network config compliance* CRIT within an hour, finding names node and `ios-no-telnet` |
| `grep -r` for a known secret in Checkmk data and journal | not found |
| Device ACL: SSH to a device from a host outside the admin VLAN | refused |
| Stop GitLab | backups continue locally; pushes resume afterwards |

## Step 11: Operations

| Task | How |
| --- | --- |
| Add a device | Prepare it (step 3), add its host key to `known_hosts`, add a line to `router.db`; Oxidized reloads the source every 10 minutes (`CONFIG_RELOAD_INTERVAL`) |
| Remove a device | Remove the line from `router.db`; its history stays in git |
| Restore a configuration | Take the version from GitLab, review it, apply it by hand or via TFTP/SCP to `startup-config` and reload in a maintenance window; for OPNsense restore `config.xml` in *System → Configuration → Backups* |
| Image update | New digest outside → transfer → `podman load` → change the digest in the unit → `systemctl --user restart oxidized`; check the next diffs for model-related noise |
| Key rotation | Yearly or when an admin leaves: new key, add to devices, replace the Podman secret, remove the old key from the devices |
| Rule changes | Merge request on the rule file, run `oxidized/tests/run-tests.sh`, install on `netbackup1` |
| Review exceptions | Monthly: findings with expired `review_by` show up as CRIT again |
| Backup of `netbackup1` | PBS backup of the VM; the configuration history is also in GitLab |

## Deliberate deviations and open items

- [ ] Full read access on Cisco: decide between privilege 15 with command authorisation via TACACS+/RADIUS and a parser view; confirm complete backups on each platform.
- [ ] OPNsense: decide between Oxidized (account with shell access) and os-git-backup; verify the config.xml element names used in the OPNsense rules on your version.
- [ ] Ed25519 user keys on all Cisco platforms in use, to drop RSA.
- [ ] Rule file: complete it from the CIS benchmark or DISA STIG of each platform.
- [ ] Vulnerabilities: compare the software versions in the backups (`show version` is part of the stored output) with the vendors' security advisories (Cisco CSAF), brought in with the other transfers.
- [ ] Oxidized has no built-in authentication for the web UI; if a browser login without SSH tunnel is needed, put a reverse proxy with FreeIPA login in front of it.

## Sources

- [Oxidized on GitHub](https://github.com/ytti/oxidized) and its documentation on [hooks](https://github.com/robertcheramy/oxidized/blob/master/docs/Hooks.md) and [configuration](https://github.com/robertcheramy/oxidized/blob/master/docs/Configuration.md) (maintainer fork)
- [Oxidized Docker/Podman notes: container user UID 30000](https://github.com/ytti/oxidized/blob/master/examples/podman-compose)
- [Cisco: RBAC role for Oxidized and RANCID on Nexus](https://www.cisco.com/c/en/us/support/docs/ios-nx-os-software/nx-os-software/215024-configure-user-rbac-for-the-oxidized-or.html)
- [OPNsense: configuration history with git (os-git-backup)](https://docs.opnsense.org/manual/git-backup.html)
- [Oxidized Nagios check example using nodes.json](https://gist.github.com/FlorianHeigl/0062fa1590fd0576e8d40ae053ec3230)
