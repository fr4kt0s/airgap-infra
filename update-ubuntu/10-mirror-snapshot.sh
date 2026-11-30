#!/usr/bin/env bash
# Internal APT mirror (air-gapped side): snapshots and channels for Ubuntu 26.04 and Docker CE.
#
# Thin wrapper around update-proxmox/10-mirror-snapshot.sh, which holds the verification and
# channel logic (InRelease signature with gpgv, hashes of all index files, optional SHA256 of
# every .deb). Ubuntu gets its own web root, so its channels move independently of Proxmox:
#
#   testing     -> the test host (e.g. a PBS restore of apps1 in an isolated network) first
#   production  -> all other Ubuntu hosts, including unattended security updates
#
# Usage (as root or as owner of $WEBROOT):
#   10-mirror-snapshot.sh create [--deep]     snapshot $INCOMING, verify, testing -> snapshot
#   10-mirror-snapshot.sh promote [NAME]      production -> NAME (default: what testing points to)
#   10-mirror-snapshot.sh rollback NAME       production back to an older snapshot
#   10-mirror-snapshot.sh verify NAME [--deep] verify a snapshot again
#   10-mirror-snapshot.sh list                show snapshots and channels
#
# Settings (environment): INCOMING (default /srv/mirror-incoming-ubuntu), WEBROOT
# (default /srv/www/repo-ubuntu), CONF (default mirrors.conf next to this script), KEEP (6).
# Needs the update-proxmox/ directory next to this one (copy both, or the whole repository).

set -Eeuo pipefail

here=$(dirname "$(readlink -f "$0")")
core="$here/../update-proxmox/10-mirror-snapshot.sh"

case "${1:-}" in
    create|promote|rollback|verify|list) ;;
    *) sed -n '2,20p' "$0"; exit 2 ;;
esac
[[ -f $core ]] || { echo "ERROR: $core not found - copy update-proxmox/ next to update-ubuntu/" >&2; exit 1; }

export INCOMING="${INCOMING:-/srv/mirror-incoming-ubuntu}"
export WEBROOT="${WEBROOT:-/srv/www/repo-ubuntu}"
export CONF="${CONF:-$here/mirrors.conf}"
export KEEP="${KEEP:-6}"
export TEST_HOSTS="${TEST_HOSTS:-the Ubuntu test host}"
export PROG="$0"

exec bash "$core" "$@"
