# Oxidized tooling

Configuration backup for switches and firewalls with [Oxidized](https://github.com/ytti/oxidized), plus a rule check and Checkmk integration. The step-by-step setup is in the [Oxidized guide](../docs/oxidized-airgap-en.md).

| File | Purpose | Goes to (on `netbackup1`) |
| --- | --- | --- |
| [`config.example`](config.example) | Oxidized configuration: SSH keys only, host key checking, git output, push to GitLab, web UI | `/srv/containers/svc-netbackup/oxidized/config/config` |
| [`router.db.example`](router.db.example) | Device list `name:ip:model:group`, no credentials | `…/oxidized/config/router.db` |
| [`quadlet/oxidized.container`](quadlet/oxidized.container) | Rootless Podman unit; keys as Podman secrets, web UI on 127.0.0.1 | `~svc-netbackup/.config/containers/systemd/` |
| [`check-configs.py`](check-configs.py) | Checks configurations against a YAML rule file; findings without configuration text | `/usr/local/share/oxidized-check/` |
| [`rules/baseline.yaml`](rules/baseline.yaml) | Starting rule set for Cisco IOS/IOS-XE and OPNsense, with schema description | `/usr/local/share/oxidized-check/rules/` |
| [`20-check-backups.sh`](20-check-backups.sh) | Exports the newest configurations from Oxidized's git repository and runs the check; errors become a CRIT status | `/usr/local/sbin/oxidized-check` |
| [`systemd/`](systemd/) | `oxidized-check.service` (sandboxed, as `svc-netbackup`) and hourly timer | `/etc/systemd/system/` |
| [`checkmk/oxidized_status`](checkmk/oxidized_status) | Checkmk local check: backup status from the Oxidized API, compliance result, check age | `/usr/lib/check_mk_agent/local/` |
| [`ci/gitlab-ci.yml.example`](ci/gitlab-ci.yml.example) | Optional: the same check in GitLab CI of the configuration project | GitLab project `netops/network-configs` |
| [`tests/run-tests.sh`](tests/run-tests.sh) | Offline tests with mock data; runs in GitHub CI | – |

## Rule file

Each rule has an `id`, `title`, `models` (Oxidized model names from `router.db`), `severity` (`crit` or `warn`), `reason`, and a regex `must_match` and/or `must_not_match` (MULTILINE; optional `flags: [dotall, ignorecase]`). Accepted deviations are listed per rule under `except` with `node`, `reason`, `ticket` and `review_by`; after that date the finding counts again. The full schema is at the top of [`rules/baseline.yaml`](rules/baseline.yaml).

```
python3 check-configs.py --rules rules/baseline.yaml --router-db router.db --configs <dir> [--checkmk FILE]
```

Exit codes: 0 no findings, 1 warnings or nodes without backup, 2 critical findings, 3 input error.

## Tested

`tests/run-tests.sh` checks, against mock Cisco and OPNsense configurations, a local bare git repository and a local HTTP server standing in for the Oxidized API:

- findings, valid and expired exceptions, nodes without backup, input errors;
- that no configuration text (e.g. an SNMP community) reaches the output or the Checkmk file;
- the wrapper's export from a bare repository and its error handling (missing or empty repository);
- the Checkmk check's states for failed, never and stale backups and an unreachable API.

Not yet run with a real Oxidized instance or real devices. Open points: the exact time format of `last.end` in `nodes.json` across Oxidized versions (the check skips the age test if it cannot parse it), the rules against real IOS-XE and OPNsense configurations, and the permissions of files Oxidized creates in the repository (the rule check must be able to read them as `svc-netbackup`).
