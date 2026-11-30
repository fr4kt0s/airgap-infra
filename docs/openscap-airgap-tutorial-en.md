# OpenSCAP in the air-gapped network: scans, reports and content updates

As of: 2026-11-29 · Scripts: [`scap/`](../scap/) · Used by: [FreeIPA guide](freeipa-airgap-rollout-en.md) (step 10), [Ubuntu hardening guide](ubuntu-hardening-en.md) (step 5), [Proxmox guide](proxmox-airgap-rollout-en.md) (step 4)

OpenSCAP answers two questions on every host: does the configuration match the hardening baseline (compliance scan), and are packages installed for which a security fix exists (vulnerability scan). In the air gap, both need content from outside; this tutorial shows how that content gets in safely, how to run and read scans by hand, and how to automate them.

## What OpenSCAP checks

| Term | Meaning |
| --- | --- |
| `oscap` | The scanner (package `openscap-scanner`). Contains no rules itself. |
| SCAP Security Guide (SSG) | The rule content from the ComplianceAsCode project, one *data stream* file per OS, e.g. `ssg-ubuntu2604-ds.xml`, `ssg-rl9-ds.xml`. |
| Profile | A named selection of rules in a data stream, e.g. `cis_level2_server`, `cis`, `stig`. |
| Tailoring file | Your local changes to a profile: rules switched off, values changed. Kept in version control. |
| XCCDF / ARF results | Machine-readable scan results (`--results-arf`); the HTML report is generated from them. |
| OVAL feed | Vulnerability definitions from the OS vendor: "package X older than version Y is affected by advisory Z". |
| Remote component | An OVAL file that a data stream references by URL; offline it must be supplied with `--local-files`. |

**Rule results**

| Result | Meaning | Action |
| --- | --- | --- |
| `pass` | Rule satisfied | none |
| `fail` | Rule violated | fix, or document as deviation (tailoring / accepted list) |
| `notapplicable` | Rule does not apply to this system (wrong platform, package not installed) | none; many of them on one host may mean the wrong data stream |
| `notchecked` | Rule has no automated check | check by hand if it matters |
| `error` | Check could not run (missing remote file, old `oscap`) | fix the scan setup |
| `notselected` | Rule not in the profile | none |

`oscap xccdf eval` exits with 0 when all selected rules pass, 2 when at least one fails, and 1 on an error.

## How content gets into the air gap

SCAP content follows the same path as packages: outside → verified bundle → transfer → snapshot on the internal mirror → `testing` → `production` → hosts.

1. **Outside**, `scap/10-fetch-scap-content.sh` downloads the SSG release, the remote OVAL files the chosen data streams reference, and the vendors' OVAL vulnerability feeds, and packs them into one `.tar` with a manifest.
2. **Transfer** of the `.tar` and its `.sha256` through your transfer process.
3. **Inside**, `scap/20-import-scap-content.sh` on the mirror server verifies the bundle and puts it into a dated snapshot; the `testing` channel points to it.
4. **One host per OS** scans with `CHANNEL=testing`; you compare the result with the previous scan.
5. **Promote**: `production` points to the new snapshot; all hosts pick it up on their next scan.

**Content sources**

| Content | Source | Integrity check | Used by |
| --- | --- | --- | --- |
| SSG release | GitHub release `scap-security-guide-<version>.zip` of ComplianceAsCode/content | SHA-512 file published next to the release zip | all hosts |
| Ubuntu OVAL | `https://security-metadata.canonical.com/oval/com.ubuntu.<codename>.usn.oval.xml.bz2` (fixed issues) and `…cve.oval.xml.bz2` (all tracked CVEs incl. unfixed) | TLS download, checksum recorded in the bundle manifest | Ubuntu 26.04 hosts |
| Debian OVAL | `https://www.debian.org/security/oval/` (`oval-definitions-<codename>`) | TLS download, checksum in the manifest | Proxmox VE, PBS |
| Rocky OVAL | `https://dl.rockylinux.org/pub/oval/org.rockylinux.rlsa-9.xml.bz2` | TLS download, checksum in the manifest | FreeIPA servers – see the note in "Per-OS notes" |

SSG releases are published as a ZIP with pre-built content plus a SHA-512 hash file. Canonical names its OVAL files `com.ubuntu.<release name>.usn.oval.xml.bz2`; the additional CVE files also cover currently unfixed issues.

**Cadence**

| Content | When to bring it in |
| --- | --- |
| OVAL feeds | weekly, and right after critical advisories – together with the package mirror transfer |
| SSG release | each new release (roughly quarterly), or when a profile you need appears (e.g. CIS for Ubuntu 26.04) |
| `openscap-scanner` package | with normal package updates; new SSG content can require a newer scanner |

### Outside: fetch and bundle

On the internet-side station (any Linux with `curl`, `unzip`, `sha512sum`):

```
cd scap
vi scap-sources.conf          # SSG_VERSION, SSG_PRODUCTS, OVAL_FEEDS
./10-fetch-scap-content.sh /transfer/outgoing
```

The script stops if the SHA-512 of the SSG zip does not match the published value. Missing data streams or feeds are not fatal but listed in `SOURCES.txt` inside the bundle and shown again at import. Before you write the bundle to the medium, look at `SOURCES.txt` for `missing` or `FAILED` lines.

To see which data streams a release contains and which remote files they need:

```
unzip -l scap-security-guide-0.1.80.zip | grep -- '-ds.xml'
grep -ohE 'xlink:href="https?://[^"]+"' ssg-ubuntu2604-ds.xml | sort -u
```

### Inside: import, test, promote

On the internal mirror server (nginx serves `/srv/www/repo/scap/` as `http://repo.intern.example.de/scap/`):

```
./20-import-scap-content.sh import /transfer/incoming/scap-bundle-2026-11-29_0930.tar
./20-import-scap-content.sh list
```

Then on one host per OS (e.g. `apps1`, `ipa1`, `pve1`), with `CHANNEL="testing"` in `/etc/scap/scan.conf`:

```
oscap-scan
diff <(sort /var/lib/scap/results/<previous>/failed-rules.txt) \
     <(sort /var/lib/scap/results/<latest>/failed-rules.txt)
```

New failures after a content update are either new rules (decide: fix or tailor) or renamed rules (update the tailoring file). When the differences are understood:

```
./20-import-scap-content.sh promote
```

`rollback <older snapshot>` sets `production` back if a content release causes trouble.

### On the hosts: automatic pickup

`oscap-scan` (installed from `scap/30-oscap-scan.sh`) downloads only what the host needs – its data stream, the referenced remote files and its OVAL feed – from the configured channel, checks each file against the manifest, and keeps the previous content as fallback. If the mirror is unreachable, it scans with the content it has and the Checkmk service *SCAP content* turns WARN. Installation: [`scap/README.md`](../scap/README.md).

## Tutorial: your first scans

This walk-through uses an Ubuntu 26.04 host; Rocky and Debian differ only in data stream, profile and feed (see "Per-OS notes"). All commands as root.

### 1. Install the scanner and fetch content

```
apt install openscap-scanner curl bzip2           # Rocky: dnf install openscap-scanner curl bzip2
install -m 0750 scap/30-oscap-scan.sh /usr/local/sbin/oscap-scan
install -d -m 0750 /etc/scap && install -m 0640 scap/scan.conf.example /etc/scap/scan.conf
oscap-scan --compliance                            # first run: fetches content
C=/var/lib/scap/content/current
ls $C/ssg $C/remote $C/oval
```

### 2. Look inside the content

```
oscap --version
oscap info $C/ssg/ssg-ubuntu2604-ds.xml
oscap info --profile xccdf_org.ssgproject.content_profile_cis_level2_server $C/ssg/ssg-ubuntu2604-ds.xml
```

`oscap info` lists the profiles and their titles. If the CIS profile you expect is missing, the content release does not contain it yet; use another profile for now and bring in a newer SSG release later.

### 3. Run a compliance scan by hand

```
DS=$C/ssg/ssg-ubuntu2604-ds.xml
P=xccdf_org.ssgproject.content_profile_cis_level2_server
mkdir -p /root/scan && cd /root/scan
oscap xccdf eval --profile $P --local-files $C/remote \
  --results-arf arf.xml --report report.html $DS
echo "exit code: $?"          # 0 all pass, 2 some fail, 1 error
```

`--local-files` points `oscap` at the pre-downloaded remote components. Without it, `oscap` warns that a data stream component points to a remote URL, and rules that need it end in `error`. In disconnected environments, scans with pre-downloaded definitions are run exactly this way.

### 4. Read the report

Copy `report.html` to your workstation and open it in a browser. It shows:

- **Score** and counts of pass/fail/other at the top;
- **Rule list**, filterable by result and severity – start with `fail` and severity *high*;
- **Per rule**: description, rationale, the check that ran, and a remediation script (Bash/Ansible) – read it, do not paste it blindly.

The same numbers on the command line:

```
grep -oE '<([a-z0-9.-]+:)?result>[a-z]+<' arf.xml | sed -E 's/.*>([a-z]+)</\1/' | sort | uniq -c
```

### 5. Check and fix a single rule

```
R=xccdf_org.ssgproject.content_rule_sshd_set_max_auth_tries
oscap xccdf eval --profile $P --local-files $C/remote --rule $R $DS
# fix by hand (e.g. MaxAuthTries 3 in /etc/ssh/sshd_config.d/00-hardening.conf), then:
oscap xccdf eval --profile $P --local-files $C/remote --rule $R $DS
```

`--rule` evaluates one rule only; it takes seconds instead of minutes and is the fastest way to confirm a fix.

### 6. Generate remediation from the results (review only)

```
oscap xccdf generate fix --fix-type bash    --result-id "" arf.xml > fix.sh
oscap xccdf generate fix --fix-type ansible --result-id "" arf.xml > fix.yml
```

The scripts contain fixes only for failed rules. On hosts with running services, never run them as a whole: copy the individual fixes you agree with into your configuration management. The hardening guides apply full remediation only once, before services are installed.

### 7. Tailoring: document deviations instead of ignoring them

A rule that must fail (e.g. "remove the DNS server" on FreeIPA) goes into the tailoring file, so the report stays clean and the deviation is visible and reviewable.

```
autotailor --new-profile-id apps_cis_l2 --output /etc/scap/tailoring.xml \
  --unselect xccdf_org.ssgproject.content_rule_package_ufw_installed \
  $DS $P
oscap info /etc/scap/tailoring.xml                 # shows the new profile ID
```

Then in `/etc/scap/scan.conf`: `TAILORING="/etc/scap/tailoring.xml"` and `TAILORED_PROFILE=` the ID shown. For a graphical editor, SCAP Workbench (package `scap-workbench`) on an admin workstation opens the data stream, lets you tick rules and change values, and saves a tailoring file.

Rules that fail temporarily (fix scheduled) go into `/etc/scap/accepted-fails.txt`, one rule ID per line. The Checkmk service *SCAP compliance* goes CRIT only for failures that are neither tailored nor accepted. Keep both files in Git and review them quarterly.

### 8. Run a vulnerability scan by hand

```
oscap oval eval --results oval-results.xml --report vulnerabilities.html \
  $C/oval/ubuntu-resolute-usn.xml | grep -c ': true$'
```

Each `true` definition is an advisory whose fixed package version is newer than the installed one. In the air gap this has two possible causes:

- the fix is on the internal mirror but not installed → update the host;
- the fix is not yet on the internal mirror → bring in the packages with the next transfer (see the update tooling in [`update/`](../update/) and [`update-proxmox/`](../update-proxmox/)).

The OVAL feed is a good trigger for the next package transfer: when it shows many `true` definitions on hosts that are fully updated from `production`, your mirror is behind.

### 9. Compare two scans

```
cd /var/lib/scap/results
ls                                                  # one directory per run
comm -13 <previous>/failed-rules.txt <latest>/failed-rules.txt   # newly failing
comm -23 <previous>/failed-rules.txt <latest>/failed-rules.txt   # fixed since last time
grep -h compliance_score */summary.txt
```

### 10. Automate

```
install -m 0644 scap/systemd/oscap-scan.service scap/systemd/oscap-scan.timer /etc/systemd/system/
install -m 0755 scap/checkmk/scap_status /usr/lib/check_mk_agent/local/scap_status
systemctl daemon-reload && systemctl enable --now oscap-scan.timer
systemctl list-timers oscap-scan.timer
```

The timer runs weekly on Sunday night with a random delay, so not all hosts scan at once. Checkmk then shows four services per host:

| Service | OK | WARN | CRIT |
| --- | --- | --- | --- |
| SCAP compliance | no unaccepted failures | – | failures not tailored and not in `accepted-fails.txt` |
| SCAP vulnerabilities | no `true` definitions | at least one advisory applies | – |
| SCAP content | bundle ≤ 14 days old | older than 14 days or mirror unreachable | older than 45 days |
| SCAP scan | last scan ≤ 14 days ago | no scan for 14 days | scan failed |

### 11. Collect reports centrally

Results stay on each host under `/var/lib/scap/results/` (root-only). Collect them with your configuration management, e.g. an Ansible play that fetches the latest `summary.txt`, `compliance.html` and `vulnerabilities.html` into an audit share. Scanning from a central host with `oscap-ssh user@host 22 xccdf eval …` also works, but needs `oscap` and privileged access on every target; local timers avoid root SSH from a scan server.

## Per-OS notes

| Hosts | Data stream | Default profile | OVAL feed | Notes |
| --- | --- | --- | --- | --- |
| Ubuntu 26.04 (apps1 …) | `ssg-ubuntu2604-ds.xml` | `cis_level2_server` (if present in the release) | `ubuntu-resolute-usn` | Check `oscap info` for the CIS profile; use the `cve` feed in addition if you want to see unfixed CVEs too |
| Rocky Linux 9 (ipa1–ipa3) | `ssg-rl9-ds.xml` (from Rocky's `scap-security-guide` RPM, not in upstream releases; see `RPM_CONTENT` in [`scap-sources.conf`](../scap/scap-sources.conf)) | `cis` (CIS Level 2 Server) | `rocky-9` | See the Rocky OVAL note below; never remediate on running IPA servers |
| Proxmox VE / PBS (Debian 13) | `ssg-debian13-ds.xml` if the release has it | `standard` | `debian-trixie` | Proxmox is hardened "defaults plus targeted", so compliance results are informational. The Debian feed does not cover Proxmox's own packages (kernel, QEMU, ZFS, PVE); they appear neither as vulnerable nor as fixed |

**Rocky OVAL.** Users reported in the Rocky Linux forum that Rocky's OVAL file `org.rockylinux.rlsa-9.xml.bz2` was no longer updated after 2024, while Red Hat builds its `rhel-9.oval.xml.bz2` daily. Check the file date when you fetch it. Red Hat's feed checks for Red Hat Enterprise Linux and does not apply to Rocky as-is. If Rocky's feed is stale, use the security metadata in the mirrored Rocky repositories instead (`dnf updateinfo list --security` on the IPA servers against the internal mirror), and keep OVAL scanning for Ubuntu and Debian.

## Updating content safely

- **New SSG release:** rule IDs can be renamed or removed. After importing to `testing`, regenerate or check the tailoring file (`autotailor` warns about unknown rule IDs; `oscap info` on the tailoring file must still work), and review new failures before promoting.
- **New profile versions** (e.g. a new CIS benchmark version) change rule selections; treat them like a new baseline: scan on `testing`, decide fix vs. tailor, document, then promote.
- **Scanner version:** if a new content release produces many `error` results, the installed `oscap` is too old; update `openscap-scanner` from the package mirror first.
- **Rollback:** `20-import-scap-content.sh rollback <snapshot>`; hosts switch back on their next run (content is fetched by manifest, so the older snapshot is picked up again).
- **Content age:** the *SCAP content* service warns after 14 days, so a stalled transfer process becomes visible.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `WARNING: Datastream component … points out to the remote …` | Remote component not supplied offline | Add `--local-files $C/remote`; make sure the fetch script downloaded the referenced file (`SOURCES.txt`) |
| Almost all rules `notapplicable` | Wrong data stream for the OS (platform/CPE check fails) | Use the data stream matching `/etc/os-release`; `oscap info` shows the platform |
| Many rules `error` | Remote files missing or `oscap` too old for the content | Check `--local-files`; update `openscap-scanner` |
| `OpenSCAP Error: Invalid epoch` in OVAL scans | Known parsing bug in older `openscap` versions with Ubuntu OVAL | Update `openscap-scanner` |
| Scan killed or very slow | Large OVAL feeds need memory and CPU | Run at night (timer), keep `MemoryMax` in the unit generous, use only the feed the host needs |
| Results change although the host did not | New content in `production` | Compare `bundle=` in `summary.txt` of both runs |
| `oscap-scan` exits "content for … not in channel" | Bundle lacks the host's data stream or feed | Add the product/feed in `scap-sources.conf`, fetch and import again |

## Open items

- [ ] First real scans: compare the counts in `summary.txt` with the HTML report to confirm the result parsing.
- [ ] Availability of a CIS Level 2 profile in `ssg-ubuntu2604-ds.xml` and of `ssg-debian13-ds.xml` in the SSG release you use.
- [ ] Current state of Rocky Linux OVAL data; decide between Rocky OVAL and `dnf updateinfo` for the IPA servers.
- [ ] Exact Debian OVAL file name for trixie (`.xml` or `.xml.bz2`) on debian.org.

## Sources

- [ComplianceAsCode/content release announcement with ZIP and SHA-512](https://www.github.com/ComplianceAsCode/content/discussions/11199)
- [Ubuntu OVAL data](https://ubuntu.com/security/oval)
- [Ubuntu documentation: OVAL](https://documentation.ubuntu.com/security/security-updates/oval/)
- [Ubuntu: check a CVE on an instance with the CVE OVAL feed](https://documentation.ubuntu.com/public-cloud/all-clouds-how-to/check-cve-on-instance/)
- [Oracle Linux: OVAL scans in disconnected environments (`--local-files`)](https://docs.oracle.com/en/operating-systems/oracle-linux/8/oscap/auditing_for_vulnerabilities_by_using_oval_definitions.html)
- [AlmaLinux OpenSCAP guide: remote data stream components](https://wiki.almalinux.org/documentation/openscap-guide-for-9)
- [Red Hat: scanning for configuration compliance and vulnerabilities (`oscap-ssh`)](https://docs.redhat.com/en/documentation/Red_Hat_Enterprise_Linux/9/html/security_hardening/scanning-the-system-for-configuration-compliance-and-vulnerabilities_security-hardening)
- [Rocky Linux forum: OVAL files stopped in 2024](https://forums.rockylinux.org/t/rocky-linux-oval-files-stopped-in-2024/18031)
- [Debian security information (OVAL)](https://www.debian.org/security/)
- [How Debian OVAL content is structured](https://avleonov.com/2023/01/10/how-debian-oval-content-is-structured/)
- [Launchpad bug 2004476: Invalid epoch with Ubuntu OVAL](https://bugs.launchpad.net/ubuntu/+source/openscap/+bug/2004476/+activity)
- [NIST NCP: Ubuntu 26.04 LTS baseline (ssg-ubuntu2604-ds.xml)](https://ncp.nist.gov/checklist/1363)
