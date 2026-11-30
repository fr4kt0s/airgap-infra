# SCAP content and scans in the air-gapped network

Scripts for the workflow described in the [OpenSCAP tutorial](../docs/openscap-airgap-tutorial-en.md).

| File | Runs on | Purpose |
| --- | --- | --- |
| [`scap-sources.conf`](scap-sources.conf) | outside | SSG release, products and OVAL feeds to fetch |
| [`10-fetch-scap-content.sh`](10-fetch-scap-content.sh) | outside (internet side) | Downloads the SSG release (checks its published SHA-512), keeps the selected data streams, takes `ssg-rl9-ds.xml` from Rocky's signed `scap-security-guide` RPM (upstream has no Rocky data stream; SHA-256 from the repository metadata and RPM signature against the pinned Rocky key), downloads the remote OVAL files they reference and the OVAL vulnerability feeds, writes `MANIFEST.sha256` and packs one `.tar` + `.sha256` |
| [`20-import-scap-content.sh`](20-import-scap-content.sh) | internal mirror server | Verifies bundle checksum and manifest, unpacks to a dated snapshot, channels `testing` / `production`, promote / rollback |
| [`30-oscap-scan.sh`](30-oscap-scan.sh) | every host (install as `/usr/local/sbin/oscap-scan`) | Fetches its content from the mirror (verified), runs the compliance scan (profile + tailoring) and the OVAL vulnerability scan, keeps results, writes the Checkmk status. Never remediates |
| [`scan.conf.example`](scan.conf.example) | every host (`/etc/scap/scan.conf`) | Channel, profile, tailoring, accepted deviations |
| [`systemd/`](systemd/) | every host | Weekly timer and hardened service unit |
| [`checkmk/scap_status`](checkmk/scap_status) | every host | Checkmk local check (services *SCAP compliance*, *SCAP vulnerabilities*, *SCAP content*, *SCAP scan*) |

## Install on a host

```sh
apt install openscap-scanner curl bzip2        # Ubuntu / Debian (Proxmox, PBS)
dnf install openscap-scanner curl bzip2        # Rocky Linux (FreeIPA)
install -m 0750 30-oscap-scan.sh /usr/local/sbin/oscap-scan
install -d -m 0750 /etc/scap
install -m 0640 scan.conf.example /etc/scap/scan.conf      # then edit
install -m 0644 systemd/oscap-scan.service systemd/oscap-scan.timer /etc/systemd/system/
install -m 0755 checkmk/scap_status /usr/lib/check_mk_agent/local/scap_status
systemctl daemon-reload && systemctl enable --now oscap-scan.timer
oscap-scan                                       # first run by hand
```

## Tested

Tested with a local web server instead of the internet and a stub in place of `oscap`: fetch with SHA-512 check, referenced remote components, a missing data stream and a missing feed (reported, not fatal), import with checksum/manifest verification and rejection of a modified bundle, promote/list, host fetch with per-file checksum check, compliance and vulnerability result parsing, accepted deviations, partial runs, unchanged content, mirror outage (scan continues with local content and warns) and the Checkmk output. The Rocky RPM step was tested against a local mock repository with a test signing key: newest build without the data stream (warning, bundle without it), pinned older build (data stream added, recorded in `SOURCES.txt` and the manifest), unknown version, wrong key fingerprint, SHA-256 mismatch and an unsigned package (all three abort). Not yet run against the real Rocky repository. Not yet run against real SSG content and a real `oscap` – check the first real scan's numbers against the HTML report.
