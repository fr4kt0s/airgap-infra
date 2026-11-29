# Security Policy

## Reporting a vulnerability

Please **do not open a public issue** for security problems in the guides or scripts
(e.g. a hardening step that weakens a system, a script that skips signature checks,
or leaked data). Use GitHub's private reporting instead:
**Security → Report a vulnerability** on this repository.

You can expect an initial reply within 7 days.

## Scope

This repository holds documentation and helper scripts for an air-gapped environment.
All hostnames, networks and paths are example values (`*.intern.example.de`,
`10.10.0.0/24`, …). It must never contain real site data: hostnames, IP plans,
passwords, keytabs, private keys, certificates or scan results from real systems.

If you find such data in the repository or its history, report it privately as above.

## Repository safeguards

- CI runs ShellCheck and a full-history gitleaks secret scan on every push and pull request.
- GitHub Actions are pinned to commit SHAs and run with a read-only token; Dependabot keeps them current.
- `.gitignore` blocks common key, credential and local-config files; only `*.example` configs are committed.
