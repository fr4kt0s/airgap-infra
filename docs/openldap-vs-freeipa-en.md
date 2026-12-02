# OpenLDAP vs. FreeIPA in the air-gapped network

As of: 2026-12-02 · Related: [FreeIPA guide](freeipa-airgap-rollout-en.md), [jump host guide](jumphost-airgap-en.md), [Ubuntu hardening guide](ubuntu-hardening-en.md), [Proxmox guide](proxmox-airgap-rollout-en.md)

This document compares OpenLDAP and FreeIPA as the identity backend of this infrastructure and answers one question: **is there an advantage in migrating to FreeIPA as soon as possible, and why?**

Every statement about a product is backed by a source at the end. Where a point is our own conclusion for this environment rather than a vendor statement, it says so.

## Short answer

Yes, migrate early, but in stages and not as a big bang.

1. **The security requirements of this environment can only be met with FreeIPA at reasonable effort.** Passkey (FIDO2) login that yields a Kerberos ticket, central sudo and host access rules, and an internal CA are part of FreeIPA. OpenLDAP is a directory server; each of these functions would have to be built and operated separately next to it.
2. **Every month on OpenLDAP adds migration debt.** Each service connected to OpenLDAP (GitLab, Artifactory, Proxmox, Ubuntu hosts) has to be reconnected later, because the IdM directory tree differs and Red Hat states that the LDAP server cannot simply be swapped. Red Hat also advises against running both directories in parallel for long.
3. **The rest of this repository is already built for FreeIPA.** The rollout guide, the tailoring role `freeipa-server`, the update tooling in [`update/`](../update/) and the jump host integration all assume FreeIPA. OpenLDAP has no guide, no tailoring role and no update tooling here.

What speaks against rushing: `ipa migrate-ds` only migrates users and groups with a defined set of attributes; sudo rules, netgroups and custom schema need manual work, and users only get Kerberos keys when they next log in. Plan it as described in [Migration path](#migration-path), and keep emergency access independent of both directories.

## What each product is

| | OpenLDAP | FreeIPA |
| --- | --- | --- |
| Type | LDAP directory server (`slapd`) with client tools and overlays | Integrated identity, policy and authentication system |
| Components | `slapd`, backends (LMDB), overlays such as `ppolicy`, `memberof`, `syncprov`, `accesslog`, `auditlog` | 389 Directory Server, MIT Kerberos KDC, Dogtag certificate system, ISC BIND (optional), SSSD on clients, web UI and `ipa` CLI |
| Authentication | LDAP bind (simple, SASL) | Kerberos (SSO), LDAP bind, passwords, OTP, passkeys (FreeIPA 4.11+ with SSSD) |
| Policy | ACLs in the directory; everything else is built by the operator | Host-based access control (HBAC), sudo rules, RBAC for administration, password policies, SELinux user mapping |
| PKI | None; certificates come from elsewhere | Integrated CA (Dogtag), automatic renewal with certmonger |
| Support model | "User supported" open-source project; commercial support from third parties (e.g. Symas) | Upstream of Red Hat Identity Management (IdM); runs on the RHEL family (Rocky Linux 9 here) |
| Packaging for our hosts | Ubuntu ships `slapd`; RHEL 8 and later no longer ship `openldap-servers` | Rocky Linux 9 DVD (BaseOS/AppStream) and the internal mirror, see the FreeIPA guide |

## Comparison by requirement

The requirements come from the decisions already taken in this repository (FreeIPA guide, jump host guide) and from the standards cited below.

### 1. Phishing-resistant MFA for administrators

NIST SP 800-63B-4 states that passwords, OTP and out-of-band authenticators are not phishing-resistant. At AAL3 the authenticator SHALL be a cryptographic authenticator with a non-exportable private key and SHALL provide phishing resistance; at AAL2 verifiers SHALL offer at least one phishing-resistant option. NIST SP 800-53 Rev. 5 requires multi-factor authentication for privileged and non-privileged accounts (IA-2(1), IA-2(2)). CISA likewise recommends phishing-resistant MFA, naming FIDO/WebAuthn and PKI-based authentication.

- **FreeIPA:** passkey (FIDO2) authentication is built in since FreeIPA 4.11 together with SSSD. The KDC issues a Kerberos ticket carrying the authentication indicator `passkey`, and policies (sudo via `pam_sss_gss`, services) can require that indicator. The FreeIPA guide (steps 8 and 9) uses exactly this.
- **OpenLDAP:** an LDAP bind carries a password; there is no FIDO2 or Kerberos authentication in `slapd` itself. MFA would have to come from separate systems (e.g. a separately operated MIT KDC with an LDAP backend, SSH certificates or FIDO2 SSH keys managed per host). That is possible, but it is our own integration work, with our own testing and our own security review.

**Conclusion (ours):** for admin login with passkeys, FreeIPA meets the requirement with vendor-documented features; OpenLDAP needs a self-built stack.

### 2. Central access control and least privilege

NIST SP 800-53 AC-2 (account management), AC-3 (access enforcement), AC-6 (least privilege) and, for automated account management, AC-2(1).

- **FreeIPA:** HBAC rules decide which group may log in to which host with which service; sudo rules are stored centrally and evaluated by SSSD; administrative rights are delegated via RBAC. Disabling a user in one place locks them out of every enrolled host and every Kerberos service.
- **OpenLDAP:** group membership is available to clients, but host access must be configured on every host (e.g. `access.conf`, SSSD `ldap_access_filter`), and sudo rules need the separate sudo LDAP schema. Consistency across hosts is our responsibility.

### 3. Certificates in the air gap

The air gap has no public CA. Internal services (IPA web UI, LDAPS for GitLab/Artifactory/Proxmox, the jump host) need certificates that every client trusts.

- **FreeIPA:** integrated CA, root certificate distributed by `ipa-client-install`, renewal by certmonger, OCSP/CRL served from the IPA servers.
- **OpenLDAP:** no CA. A separate CA must be operated, and its renewal and revocation processes built.

### 4. Supply chain and patching in the air gap

Every package that enters the air gap must come through the verified mirror process ([`update/`](../update/), [`update-ubuntu/`](../update-ubuntu/)).

- **FreeIPA:** all server packages are on the Rocky Linux 9 DVD and in the internal Rocky mirror. Updates, pre-checks and backups are already scripted in [`update/20-ipa-update.sh`](../update/20-ipa-update.sh).
- **OpenLDAP:** Red Hat removed `openldap-servers` in RHEL 8 and later. Rocky Linux rebuilds RHEL, so its BaseOS/AppStream repositories do not provide it either (verify with `dnf list openldap-servers` against the internal mirror). On Rocky this means an additional third-party repository and its signing key in the mirror process. On Ubuntu, `slapd` is in the archive, but the OpenLDAP project itself describes its software as "user supported"; vendor support comes from Canonical's packaging or a commercial provider.

### 5. Hardening and attack surface

Here OpenLDAP has the advantage, and it should be stated plainly.

- **OpenLDAP:** one daemon, one or two ports (389/636). Few deviations from the CIS benchmark beyond "do not run an LDAP server".
- **FreeIPA:** LDAP, Kerberos, HTTP(S), DNS and the CA on one server. The FreeIPA guide documents the resulting CIS deviations (DNS server, web server, LDAP server, GSSAPI for SSH) with compensating measures. More components mean more to patch and monitor.

**Conclusion (ours):** FreeIPA's larger surface is a real cost. It is accepted because FreeIPA replaces several systems (KDC, CA, sudo/HBAC distribution) that would otherwise each add their own surface next to OpenLDAP; the deviations are documented and compensated in the FreeIPA guide.

### 6. Operations and complexity

- **OpenLDAP:** simple to start, but every function beyond the directory is custom. Replication, schema and ACLs are configured in `cn=config`.
- **FreeIPA:** more complex to install (DNS, time and certificates must be right), but day-to-day administration goes through one web UI and CLI. Multi-master replication with topology management is built in. Major version upgrades (Rocky 9 → 10) are done by adding new replicas and removing the old ones, as described in the FreeIPA guide, step 11.

### 7. Application integration

GitLab, Artifactory and Proxmox only need LDAP for their user lookups. FreeIPA's 389 Directory Server serves that (FreeIPA guide, steps 12 and 13). Here OpenLDAP and FreeIPA are equivalent; the difference is the DN layout, which is why each application has to be reconfigured when moving from one to the other.

## Summary table

| Requirement | OpenLDAP | FreeIPA |
| --- | --- | --- |
| Phishing-resistant MFA (passkeys) with SSO | Self-built, outside `slapd` | Built in (4.11+), with Kerberos indicators |
| Central HBAC and sudo | Per host / extra schema | Built in |
| Internal CA | Separate system | Built in |
| Packages from the existing Rocky mirror | No (removed from RHEL 8+) | Yes |
| Attack surface on the server | Small | Larger, documented CIS deviations |
| Initial complexity | Low | Higher |
| LDAP for applications | Yes | Yes |
| Existing guide, tailoring role and update tooling in this repo | No | Yes |

## Is an early migration an advantage?

Yes, for these reasons:

1. **Security requirements apply now, not after migration.** As long as admins authenticate against OpenLDAP with passwords, the environment does not meet the phishing-resistant MFA that NIST SP 800-63B-4 requires at AAL3 and that the decisions in the FreeIPA guide assume.
2. **Migration cost grows with every connected system.** Red Hat states that clients have to be reconfigured, because the IdM DN tree differs from the LDAP server's. Each additional service connected to OpenLDAP is one more reconfiguration later.
3. **Long parallel operation is discouraged.** Red Hat: "Do not run both an LDAP directory service and the IdM server for very long in parallel", because user data becomes inconsistent. Starting early allows a short, planned cut-over instead of a long drift.
4. **Kerberos keys only exist after a login.** Migrated password hashes cannot be turned into Kerberos keys; keys are created when the user next authenticates (via SSSD or the `/ipa/migration` page). Accounts that are rarely used stay without keys for a long time, so it helps to start before the user base grows.
5. **One set of tooling.** The repository's update tooling, tailoring role and runbooks already target FreeIPA; maintaining a second identity stack means a second patch, scan and backup process.

And with these limits:

- **Not a big bang.** Red Hat strongly recommends a test LDAP environment and a test migration first.
- **Manual parts.** `ipa migrate-ds` migrates users and groups only. Entries with custom object classes or attributes are not migrated; sudo rules must be recreated manually; netgroups should become host groups; UID/GID ranges must be checked against the IdM ID range.
- **Emergency access stays independent.** As in the jump host guide (step 12), break-glass access must work without FreeIPA, and without OpenLDAP.

## Migration path

Based on Red Hat's procedure "Migrating from an LDAP directory to IdM" (RHEL 9). Steps in brackets are our additions for this environment.

1. Build FreeIPA as in the [FreeIPA guide](freeipa-airgap-rollout-en.md) (steps 1 to 7), including at least one replica.
2. (Build a test copy: an OpenLDAP export restored into a test instance and a test IPA server, and run the whole migration there first.)
3. Check UID/GID ranges; create an ID range in IdM for the migrated IDs if needed. Install any custom schema that must be kept.
4. Disable the compat plugin (`ipa-compat-manage disable`), restart `dirsrv.target`, enable migration mode (`ipa config-mod --enable-migration=TRUE`).
5. Run `ipa migrate-ds` over LDAPS (`--ca-cert-file`, `ldaps://…:636`) with a bind DN that can read `userPassword`; use `--schema=RFC2307` if the OpenLDAP groups use `memberUid`.
6. Re-enable the compat plugin if needed, restart, and switch migration mode off once all users have migrated their passwords.
7. Recreate sudo rules and netgroups (as host groups) in IdM; define HBAC rules; then switch off the `allow_all` HBAC rule (FreeIPA guide, step 7).
8. Enroll clients with `ipa-client-install` (FreeIPA guide, step 9) so that SSSD creates the Kerberos keys transparently at the next login. Monitor with `ldapsearch` for users with a password but no `krbPrincipalKey`.
9. Move applications to the IdM LDAP tree one by one (FreeIPA guide, steps 12 and 13).
10. Enroll admin passkeys and require the `passkey` indicator (FreeIPA guide, steps 8 and 9).
11. Make OpenLDAP read-only, keep a final `slapcat` export offline, then decommission it.

## When OpenLDAP is still the better tool

(Our assessment.) A small, self-contained directory for a single application, a system that must not depend on DNS, Kerberos and time synchronisation, or a host that is deliberately kept outside the identity domain (such as the self-contained jump host variant) are cases where an LDAP server or local accounts are simpler. These are exceptions; they do not change the recommendation for the central identity system.

## Sources

- [Red Hat: What should we use instead of openldap-servers in RHEL 8 and later? ("The openldap-servers package was removed in RHEL8 and later.")](https://access.redhat.com/solutions/3816971)
- [Red Hat: Migrating from an LDAP directory to IdM (RHEL 9)](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/migrating_to_identity_management_on_rhel_9/migrating-from-an-ldap-directory-to-idm_migrating-to-idm-from-external-sources)
- [FreeIPA: About (components)](https://www.freeipa.org/page/About)
- [FreeIPA: Migration how-to](https://www.freeipa.org/page/Howto/Migration)
- [FreeIPA 4.11 release notes (passkeys)](https://www.freeipa.org/release-notes/4-11-0-beta.html)
- [Red Hat: Passkey authentication in IdM (RHEL 10)](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/html/managing_idm_users_groups_hosts_and_access_control_rules/enabling-passkey-authentication-in-idm-environment)
- [OpenLDAP 2.6 LTS release announcement ("OpenLDAP Software is user supported")](https://openldap.org/software/release/announce_lts.html)
- [OpenLDAP 2.6 Administrator's Guide: Overlays](https://www.openldap.org/doc/admin26/overlays.html)
- [Ubuntu Server docs: Install and configure OpenLDAP](https://ubuntu.com/server/docs/how-to/openldap/install-openldap/index.html)
- [389 Directory Server: OpenLDAP to 389 DS migration design](https://www.port389.org/docs/389ds/design/openldap2ds)
- [NIST SP 800-63B-4: Authentication and Authenticator Management](https://pages.nist.gov/800-63-4/sp800-63b.html)
- [NIST SP 800-53 Rev. 5: Security and Privacy Controls](https://csrc.nist.gov/pubs/sp/800/53/r5/upd1/final)
- [CISA: Implementing Phishing-Resistant MFA (fact sheet)](https://www.cisa.gov/sites/default/files/publications/fact-sheet-implementing-phishing-resistant-mfa-508c.pdf)
