#!/usr/bin/env bash
# Export the newest configurations from Oxidized's git repository and check them against
# the rule file. Run by oxidized-check.service (as svc-netbackup) or by hand.
#
#   20-check-backups.sh            check, print findings, write the Checkmk status file
#   20-check-backups.sh --quiet    only write the status file (for the timer)
#
# Settings (environment variables, defaults below):
#   OX_REPO     Oxidized's bare git repository (output.git.repo, seen from the host)
#   OX_ROUTERDB router.db used by Oxidized
#   RULES       rule file
#   STATE_DIR   where checkmk.txt is written (read by the Checkmk local check)
#
# Exit codes as check-configs.py: 0 OK, 1 warnings, 2 critical findings, 3 error.

set -Eeuo pipefail

BASE="${BASE:-/srv/containers/svc-netbackup/oxidized}"
OX_REPO="${OX_REPO:-$BASE/config/repo/network.git}"
OX_ROUTERDB="${OX_ROUTERDB:-$BASE/config/router.db}"
RULES="${RULES:-/usr/local/share/oxidized-check/rules/baseline.yaml}"
CHECKER="${CHECKER:-/usr/local/share/oxidized-check/check-configs.py}"
STATE_DIR="${STATE_DIR:-/var/lib/oxidized-check}"

QUIET=()
case "${1:-}" in
    "") ;;
    --quiet) QUIET=(--quiet) ;;
    *) sed -n '2,15p' "$0"; exit 3 ;;
esac

status_error() {   # make the failure visible in Checkmk instead of leaving an old result
    mkdir -p "$STATE_DIR"
    printf '2 "Network config compliance" - check failed: %s\n' "$1" >"$STATE_DIR/checkmk.txt.tmp"
    mv -f "$STATE_DIR/checkmk.txt.tmp" "$STATE_DIR/checkmk.txt"
    echo "ERROR: $1" >&2
    exit 3
}
trap 'status_error "aborted at line $LINENO"' ERR

[[ -d $OX_REPO ]]      || status_error "repository not found: $OX_REPO"
[[ -r $OX_ROUTERDB ]]  || status_error "router.db not readable: $OX_ROUTERDB"
[[ -r $RULES ]]        || status_error "rule file not readable: $RULES"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The repository belongs to the container's (sub)UID; safe.directory lets git read it anyway.
if ! git -c safe.directory='*' --git-dir="$OX_REPO" rev-parse --verify -q HEAD >/dev/null; then
    status_error "no commit in $OX_REPO yet (has Oxidized backed up anything?)"
fi
git -c safe.directory='*' --git-dir="$OX_REPO" archive --format=tar HEAD | tar -x -C "$work"
commit=$(git -c safe.directory='*' --git-dir="$OX_REPO" log -1 --format='%h %cI')

rc=0
python3 "$CHECKER" --rules "$RULES" --router-db "$OX_ROUTERDB" --configs "$work" \
    --checkmk "$STATE_DIR/checkmk.txt" "${QUIET[@]}" || rc=$?
(( rc == 3 )) && status_error "check-configs.py failed (see journal)"
(( ${#QUIET[@]} )) || echo "checked commit $commit"
exit "$rc"
