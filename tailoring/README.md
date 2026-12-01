# OpenSCAP tailoring as code

This folder holds the deviations from the CIS profiles, per role and per host, in a form that can be reviewed, traced and audited. It replaces hand-made `autotailor` calls on the servers.

The example is the FreeIPA server `ipa1` (Rocky Linux 9, CIS Level 2 Server, see the [FreeIPA guide](../docs/freeipa-airgap-rollout-en.md)). Other roles follow the same pattern.

## Contents

| Path | Purpose |
| --- | --- |
| [`roles/freeipa-server.yaml`](roles/freeipa-server.yaml) | Deviations that apply to every FreeIPA server. One file per role. |
| [`hosts/ipa1.yaml`](hosts/ipa1.yaml) | The host `ipa1`: inherits its role and lists host-only deviations. One file per host. |
| [`roles/ubuntu-app.yaml`](roles/ubuntu-app.yaml), [`hosts/apps1.yaml`](hosts/apps1.yaml) | Ubuntu 26.04 application servers (CIS Level 2), **provisional** until the first scan with 26.04 content |
| [`roles/jumphost.yaml`](roles/jumphost.yaml), [`hosts/jump1.yaml`](hosts/jump1.yaml) | Ubuntu 26.04 jump hosts (CIS Level 2, SSH relay to the management network, see the [jump host guide](../docs/jumphost-airgap-en.md)), **provisional** like `ubuntu-app` |
| [`roles/proxmox-ve.yaml`](roles/proxmox-ve.yaml), [`roles/proxmox-backup.yaml`](roles/proxmox-backup.yaml) | Proxmox VE nodes and PBS (Debian 13 `standard`, informational), **provisional** until the first real scan |
| [`reports/`](reports/) | Generated deviation tables for the acceptance and for auditors (one per role and host). Committed, never edited. |
| [`tailor.py`](tailor.py) | Checks the YAML, writes the reports, builds the tailoring XML and verifies it with `oscap`. |
| `dist/` | Build output (tailoring XML + `.sha256`). Not committed. |
| [`../.github/workflows/tailoring.yml`](../.github/workflows/tailoring.yml) | CI for every change, plus a weekly check for overdue reviews. |

## Ground rules

1. **The YAML is the only source.** The tailoring XML and the reports are generated from it. Nobody edits the XML or runs `autotailor` on a server.
2. **Every deviation is justified.** Each entry states the reason, the compensating control, a ticket, who approved it, since when it applies and when it must be reviewed again (at most one year).
3. **One deviation per commit**, with fixed trailers in the commit message. So `git log` answers "who changed what, when and why" for every single rule.
4. **Nothing disappears silently.** A deviation that is no longer needed is revoked in its own commit with a reason. The entry is then gone from the YAML, but its whole history stays in Git.
5. **Changes go through a pull request** with review by someone other than the approver. Only `main` is released, and each release is a signed tag.
6. **Permanent or temporary?** A rule the host can never meet goes into tailoring. A failure that will be fixed (for example, the fix is not yet on the internal mirror) goes into `/etc/scap/accepted-fails.txt` on the host, with a date. It does not go here.

Real site data stays out of this repository (see [SECURITY.md](../SECURITY.md)). The example files use the example host names of the guides. For the real site, copy this folder and the workflow into the internal GitLab and keep the same process there ([GitLab CI](#gitlab-ci) at the end).

## One-time setup

1. **Tools on the admin workstation:**

    ```sh
    dnf install python3-pyyaml openscap-scanner openscap-utils    # Rocky / Fedora
    apt install python3-yaml openscap-scanner openscap-utils       # Ubuntu / Debian
    ```

2. **Content to check against.** `tailor.py` checks every rule ID against an SSG data stream, because IDs change between SSG releases. Use the release pinned in [`scap/scap-sources.conf`](../scap/scap-sources.conf):

    ```sh
    source scap/scap-sources.conf
    curl -fLO "$SSG_BASE/v$SSG_VERSION/scap-security-guide-$SSG_VERSION.zip"
    curl -fLO "$SSG_BASE/v$SSG_VERSION/scap-security-guide-$SSG_VERSION.zip.sha512"
    sha512sum -c "scap-security-guide-$SSG_VERSION.zip.sha512"
    mkdir -p ~/ssg && unzip -j -o "scap-security-guide-$SSG_VERSION.zip" '*/ssg-rhel9-ds.xml' -d ~/ssg
    ```

    In the air gap, take the data streams from the content bundle on the internal mirror instead (see [`scap/README.md`](../scap/README.md)). `python3 tailoring/tailor.py datastreams` lists the files needed.

3. **Protect `main`** (repository settings, branch protection rule):
    - require a pull request with at least one approval
    - require review from Code Owners
    - require the status checks `tailoring` and `ci`
    - require signed commits
    - do not allow force pushes

4. **Owners.** Add a second reviewer for `/tailoring/` in [`.github/CODEOWNERS`](../.github/CODEOWNERS), so that nobody approves their own deviation.

All commands below are run from the repository root. `DS=~/ssg` is the folder with the data streams.

## Step 1: Find out what needs a deviation

Scan the host with the base profile, without tailoring, after all services are installed:

```sh
oscap xccdf eval --profile xccdf_org.ssgproject.content_profile_cis \
  --report /root/cis-baseline.html /usr/share/xml/scap/ssg/content/ssg-rl9-ds.xml
```

For every failed rule, decide:
- **Fix it** on the host. This is the normal case.
- **Accept it temporarily** in `accepted-fails.txt`, if a fix is planned.
- **Deviate permanently** through tailoring (step 2), only if the role cannot work otherwise. For example, FreeIPA needs its DNS server, so `package_bind_removed` must fail.

Note the rule ID (the part after `content_rule_`, e.g. `package_bind_removed`). Note the scan date and the result, because they go into the commit message.

## Step 2: Add a deviation

Worked example: `ipa1` alone needs a longer shell timeout of 15 minutes. All other IPA servers keep the CIS value. This is an illustration, not part of the example files.

1. **Branch:**

    ```sh
    git switch -c tailoring/ipa1-shell-timeout main
    ```

2. **Edit the YAML.** If the deviation applies to every host of the role, it goes in `roles/<role>.yaml`. If it applies to this host only, it goes in `hosts/<host>.yaml`. Here it is host-only, so append to `deviations:` in `hosts/ipa1.yaml` (and replace `[]`):

    ```yaml
    deviations:
      - variable: var_accounts_tmout
        action: set-value
        value: "900"
        reason: Long-running ipa-replica-manage and backup jobs are run interactively on ipa1 only.
        compensation: Admin access to ipa1 only from the admin VLAN; session recording via tlog.
        ticket: SEC-110
        approved_by: ISO (j.doe)
        since: 2026-12-02
        review_by: 2027-06-02
    ```

    Field reference:

    | Field | Content |
    | --- | --- |
    | `rule` | Short rule ID, for `unselect` (do not check) or `select` (check in addition) |
    | `variable` + `value` | Short variable ID and the new value, for `set-value`. Quote the value. |
    | `action` | `unselect`, `select` or `set-value` |
    | `reason` | Why the host cannot meet the rule |
    | `compensation` | What reduces the remaining risk |
    | `ticket` | Change or risk ticket where the decision is recorded |
    | `approved_by` | Who accepted the risk (role and name) |
    | `since` | Date the deviation applies from |
    | `review_by` | Date by which it must be re-approved or revoked; at most 366 days after `since` |

3. **Check against the content and regenerate the reports:**

    ```sh
    python3 tailoring/tailor.py check --ds-dir $DS
    python3 tailoring/tailor.py report
    git diff tailoring/reports/
    ```

    `check` fails on:
    - unknown or missing fields
    - an unknown rule, variable or profile ID
    - an entry that appears twice for the same host
    - a review date that is overdue or more than a year after `since`

    It warns when an `unselect` has no effect, because the base profile does not select the rule anyway, or when a value is not one of the predefined values.

4. **Commit, with exactly one deviation in the commit:**

    ```sh
    git add tailoring/hosts/ipa1.yaml tailoring/reports/
    git commit -S
    ```

    ```
    tailoring(ipa1): set var_accounts_tmout to 900

    Interactive replica and backup jobs on ipa1 exceed the 10-minute CIS
    shell timeout. Compensated by admin-VLAN-only access and tlog.

    Scan-Ref: ipa1 2026-12-01, accounts_tmout fail
    Variable: var_accounts_tmout
    Ticket: SEC-110
    ```

5. **Push and open a pull request.** The template has a checklist for tailoring changes. CI runs all checks again against the pinned SSG release and lets `oscap` load the built files. The reviewer reads the YAML diff and the report diff, which show the same change in two forms.

6. **Merge**, then release (step 5).

### Commit messages

- **Subject:** `tailoring(<role or host>): <verb> <ID>`. The verbs are `unselect`, `select`, `set`, `re-approve`, `change`, `revoke`, plus `add role` / `add host` when a new file is created.
- **Body:** the reason in a sentence or two, and the scan evidence.
- **Trailers** (last paragraph, one per line):
    - `Rule: <id>` or `Variable: <id>`, one line per entry
    - `Ticket: <id>`
    - optional `Scan-Ref: <host> <date>, <result>`

CI rejects a pull request whose commits change `roles/` or `hosts/` without the subject format, a `Ticket:` trailer and a `Rule:` or `Variable:` trailer.

## Step 3: Change an existing deviation

Typical changes:
- **re-approve:** the review is due and the deviation is still needed. Set a new `review_by`, and update `approved_by` and `ticket` if they changed.
- **change:** a new value, or a better reason or compensation.
- **move:** a host deviation becomes a role deviation, or the other way round.

Follow step 2 with the matching verb, for example:

```
tailoring(freeipa-server): re-approve package_bind_removed

Integrated DNS still required; compensation unchanged (re-checked
firewalld zones on ipa1-ipa3).

Rule: package_bind_removed
Ticket: SEC-131
```

Leave `since` unchanged when re-approving: it records when the deviation started. A move is one commit that removes the entry from one file and adds it to the other. The trailers name the rule and the commit body says "moved".

## Step 4: Revoke a deviation

When the reason is gone (for example, the service was removed), the rule must be checked again.

1. **Prove the host now passes the rule.** Scan a `testing` host with the base profile, or with `--rule xccdf_org.ssgproject.content_rule_<id>`.
2. **Delete the entry** from the YAML, then run `check` and `report`.
3. **Commit:**

    ```
    tailoring(freeipa-server): revoke sshd_disable_gssapi_auth

    Admins now log in with SSH certificates; GSSAPI no longer needed.
    Rule passes on ipa3 (testing) after setting GSSAPIAuthentication no.

    Scan-Ref: ipa3 2027-03-04, sshd_disable_gssapi_auth pass
    Rule: sshd_disable_gssapi_auth
    Ticket: SEC-140
    ```

The full life of a rule stays visible:

```sh
git log -p --grep 'sshd_disable_gssapi_auth' -- tailoring/    # every change with its diff
git log --format='%h %as %an %s' --grep 'Ticket: SEC-103'      # everything done under one ticket
git blame tailoring/roles/freeipa-server.yaml                  # who last touched each line
```

## Step 5: Release and deploy

A release is a signed tag per role. Its version goes into the tailoring file and shows in every scan report.

- **Major:** the base profile or the SSG release changed.
- **Minor:** a deviation was added or revoked.
- **Patch:** only reasons, compensations or review dates changed.

1. **Tag on `main`:**

    ```sh
    git switch main && git pull --ff-only
    git tag -s tailoring/freeipa-server/v1.1.0 -m "freeipa-server tailoring 1.1.0: SEC-110"
    git push origin tailoring/freeipa-server/v1.1.0
    ```

2. **Build from the tag and verify.** Build the role and every host of the role, because a host file always includes its role:

    ```sh
    git switch --detach tailoring/freeipa-server/v1.1.0
    python3 tailoring/tailor.py build freeipa-server ipa1 --version 1.1.0 --ds-dir $DS --out tailoring/dist
    python3 tailoring/tailor.py verify freeipa-server ipa1 --ds-dir $DS --out tailoring/dist
    ```

    The build writes `<target>-tailoring.xml` and `<target>-tailoring.xml.sha256`. The XML records the version, the commit and the source files in the profile description, and each entry has a comment with ticket and reason.

    Hosts without their own file (here `ipa2`, `ipa3`) use the role file `freeipa-server-tailoring.xml`.

3. **Transfer into the air gap** together with the next SCAP content transfer, and verify the checksum on the inside:

    ```sh
    sha256sum -c ipa1-tailoring.xml.sha256
    ```

4. **Install on the `testing` host first** (the host with `CHANNEL="testing"` in `/etc/scap/scan.conf`), then scan:

    ```sh
    install -m 0644 ipa1-tailoring.xml /etc/scap/tailoring.xml
    # /etc/scap/scan.conf:
    #   TAILORING="/etc/scap/tailoring.xml"
    #   TAILORED_PROFILE="xccdf_org.ssgproject.content_profile_freeipa_server_cis"
    oscap-scan
    ```

    Check that the HTML report shows the profile title and version 1.1.0, and that the deviations appear as "notselected".

5. **Roll out to the other hosts** of the role, and remove entries from `accepted-fails.txt` that the release now covers.

To find out later which release a host runs, the HTML report of each scan shows the profile description with version and commit. On the host:

```sh
grep -o 'version [0-9.]*, generated[^<]*' /etc/scap/tailoring.xml
```

## Step 6: Upgrade the SSG release

Rule IDs can be renamed or removed, and new CIS rules appear. Treat an upgrade as its own pull request.

1. Change only `SSG_VERSION` in [`scap/scap-sources.conf`](../scap/scap-sources.conf).
2. Fetch the new data streams into `$DS` and run `python3 tailoring/tailor.py check --ds-dir $DS`.
3. If a rule was renamed, change the ID in the YAML in its own commit (`tailoring(<role>): change <old-id> to <new-id>`, trailers with both IDs).
4. After merging, import the new content to the `testing` channel and scan the testing host. New failures are handled as in step 1.
5. Release with a new major version (step 5). Then promote content and tailoring to `production` together.

## Step 7: Regular review

- **Weekly CI run:** it fails when a `review_by` date has passed. `check` warns 30 days before. GitHub emails the repository owner about the failed scheduled run.
- **Each due deviation is either re-approved (step 3) or revoked (step 4).** Never just move the date without a ticket.
- **Quarterly:** compare the reports with the latest scan of each host. Every "notselected" rule in the scan must be in the report, and the host's `accepted-fails.txt` must be empty or have a date for each entry.

## Answering an auditor

| Question | Where |
| --- | --- |
| Which CIS rules are not checked on ipa1, and why? | [`reports/ipa1.md`](reports/ipa1.md) |
| Who approved it, and when? | the `approved_by` and `since` columns, and the ticket |
| What changed since the last audit? | `git log --since=<date> --format='%h %as %an %s' -- tailoring/roles tailoring/hosts` |
| Is the reviewed file the one on the host? | the version and commit in the scan report's profile description; `sha256sum` against the release artefact |
| Was the change reviewed? | the merged pull request linked from the commit, and the signed tag |

## Command reference

```sh
python3 tailoring/tailor.py list                         # targets, their data stream, number of deviations
python3 tailoring/tailor.py datastreams                  # data streams needed for --ds-dir
python3 tailoring/tailor.py check [--ds-dir DIR]         # schema, dates, duplicates; IDs with --ds-dir
python3 tailoring/tailor.py report [--check]             # write or compare reports/
python3 tailoring/tailor.py build TARGET... --out DIR [--ds-dir DIR] [--version V]
python3 tailoring/tailor.py verify TARGET... --out DIR --ds-dir DIR       # needs oscap
python3 tailoring/tailor.py check-commits BASE HEAD      # commit subject and trailers
```

`--today YYYY-MM-DD` sets the reference date for the review checks, and `--warn-days N` sets how many days ahead `check` warns (default 30).

### GitLab CI

The same checks in the internal GitLab, assuming the data streams are on a runner path or come from the internal SCAP mirror:

```yaml
tailoring:
  image: registry.intern.example.de/rockylinux:9
  rules:
    - changes: [tailoring/**/*, scap/scap-sources.conf]
    - if: $CI_PIPELINE_SOURCE == "schedule"
  script:
    - dnf -y install python3-pyyaml openscap-scanner git
    - python3 tailoring/tailor.py check --ds-dir /srv/scap/production/ssg
    - python3 tailoring/tailor.py report --check
    - '[ -z "$CI_MERGE_REQUEST_DIFF_BASE_SHA" ] || python3 tailoring/tailor.py check-commits "$CI_MERGE_REQUEST_DIFF_BASE_SHA" "$CI_COMMIT_SHA"'
```

Add a weekly pipeline schedule for the review dates.

## Known limitations

- **No Rocky data stream upstream.** The upstream SSG releases have no `ssg-rl9-ds.xml`. `scap/10-fetch-scap-content.sh` takes it from Rocky's signed `scap-security-guide` package (`RPM_CONTENT` in `scap-sources.conf`). CI therefore checks the FreeIPA rule IDs against `ssg-rhel9-ds.xml` (`check_datastream` in the role file), which the Rocky package is rebuilt from. Run `check --ds-dir` against the Rocky data stream from the package too, before a release.
- **Ubuntu 26.04 and Proxmox roles are provisional.** SSG 0.1.83 contains `ssg-ubuntu2604-ds.xml`, but with no profiles yet, so `ubuntu-app` and `jumphost` are checked against the Ubuntu 24.04 content (`check_datastream`). Switch `check_datastream` to `ssg-ubuntu2604-ds.xml` once a release has the CIS profile. Confirm all entries of `ubuntu-app`, `jumphost`, `proxmox-ve` and `proxmox-backup` against the first real scan of each role.
- **`set-value` is checked, but not verified in a scan.** `verify` confirms that each `select`/`unselect` takes effect. For a `set-value`, it only confirms that the variable exists.
