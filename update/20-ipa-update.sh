#!/usr/bin/env bash
# Update a FreeIPA server from the internal repository - ONE server per run.
# Update replicas one after another, never at the same time.
#
# Run as root on the IPA server:
#   20-ipa-update.sh            pre-checks, backup, update, post-checks
#   20-ipa-update.sh --check    pre-checks only, show pending updates
#   20-ipa-update.sh --reboot   reboot at the end if needed
#   20-ipa-update.sh --force    continue despite healthcheck findings (deliberately!)
#
# Log: /var/log/ipa-airgap-update/<timestamp>.log

set -Eeuo pipefail

REPOS="${REPOS:-intern-*}"                       # use the internal repos only
BACKUP_DIR=/var/lib/ipa/backup
MIN_BACKUP_FREE_GB="${MIN_BACKUP_FREE_GB:-5}"
MAX_OFFSET_S="${MAX_OFFSET_S:-1}"                # clock offset (s) above which the run aborts
LOGDIR=/var/log/ipa-airgap-update

CHECK_ONLY=0; REBOOT=0; FORCE=0
for a in "$@"; do
    case $a in
        --check)  CHECK_ONLY=1 ;;
        --reboot) REBOOT=1 ;;
        --force)  FORCE=1 ;;
        *) sed -n '2,12p' "$0"; exit 2 ;;
    esac
done

[[ $EUID -eq 0 ]] || { echo "Please run as root." >&2; exit 1; }
mkdir -p "$LOGDIR"
LOG="$LOGDIR/$(date '+%Y-%m-%d_%H%M%S').log"
exec > >(tee -a "$LOG") 2>&1

exec 9>/run/ipa-airgap-update.lock
flock -n 9 || { echo "Already running." >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*"; }
die()  { printf '\nERROR: %s\nLog: %s\n' "$*" "$LOG" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

DNF=(dnf --disablerepo='*' --enablerepo="$REPOS")
PKGS=(ipa-server 389-ds-base pki-ca krb5-server sssd bind)
versions() { rpm -q "${PKGS[@]}" 2>/dev/null | grep -v 'not installed' || true; }

healthcheck() {
    if ! command -v ipa-healthcheck >/dev/null; then
        warn "ipa-healthcheck not installed (dnf install ipa-healthcheck)"
        return 0
    fi
    local rc=0
    ipa-healthcheck --failures-only --output-type human || rc=$?
    if (( rc != 0 )); then
        (( FORCE )) && { warn "healthcheck reports failures - continuing because of --force"; return 0; }
        die "healthcheck reports failures (details above). Fix them first or use --force deliberately."
    fi
    ok "healthcheck clean"
}

ipa_running() {   # wait up to 5 minutes for all services to run
    local _
    for _ in {1..10}; do
        ipactl status >/dev/null 2>&1 && { ok "all IPA services running"; return 0; }
        sleep 30
    done
    ipactl status || true
    die "IPA services not fully running"
}

# --- 1. Pre-checks ----------------------------------------------------------
step "Pre-checks on $(hostname -f)"
command -v ipactl >/dev/null && rpm -q ipa-server >/dev/null || die "not a FreeIPA server"
ok "channel: $(cat /etc/dnf/vars/repochannel 2>/dev/null || echo 'not set!')"

leap=$(chronyc -n tracking | awk -F': ' '/^Leap status/ {print $2}')
offset=$(chronyc -n tracking | awk '/^System time/ {print $4}')
[[ $leap == Normal ]] || die "time not synchronised (chrony leap status: $leap)"
awk -v o="$offset" -v m="$MAX_OFFSET_S" 'BEGIN { exit !(o <= m) }' \
    || die "clock offset ${offset}s > ${MAX_OFFSET_S}s - Kerberos risk"
ok "time synchronised (offset ${offset}s)"

ipactl status >/dev/null 2>&1 || { ipactl status || true; die "not all IPA services are running"; }
ok "all IPA services running"

healthcheck

step "Pending updates from $REPOS"
rc=0
updates=$("${DNF[@]}" -q --refresh check-update) || rc=$?
case $rc in
    0)   ok "system is up to date - nothing to do"; exit 0 ;;
    100) printf '%s\n' "$updates" | sed '/^$/d' ;;
    *)   die "dnf check-update failed (repo reachable? channel correct?)" ;;
esac
step "IPA-relevant among them"
printf '%s\n' "$updates" \
    | grep -E '^(ipa|python3-ipa|389-ds|pki-|krb5|sssd|bind|certmonger|httpd|mod_|slapi|samba|nss|openldap)' \
    || echo "    (none)"

(( CHECK_ONLY )) && { step "Check only (--check) - no changes"; exit 0; }

# --- 2. Backup --------------------------------------------------------------
step "Backup (ipa-backup stops IPA on this server for a few minutes)"
free_gb=$(df -BG --output=avail "$BACKUP_DIR" | tail -1 | tr -dc '0-9')
(( free_gb >= MIN_BACKUP_FREE_GB )) || die "only ${free_gb} GB free in $BACKUP_DIR"
ipa-backup
backup=$(ls -1dt "$BACKUP_DIR"/ipa-full-* | sed -n 1p)
ok "Backup: $backup"
warn "also copy the backup off this server (it contains keys - store it protected!)"
ipa_running

# --- 3. Update --------------------------------------------------------------
step "Versions before"
before=$(versions); printf '%s\n' "$before"

step "Update"
"${DNF[@]}" -y upgrade

after=$(versions)
step "Versions after"; printf '%s\n' "$after"

if [[ $(grep '^ipa-server-' <<<"$before") != $(grep '^ipa-server-' <<<"$after") ]]; then
    step "ipa-server-upgrade (runs automatically with the package)"
    if grep -q 'The ipa-server-upgrade command was successful' < <(tail -n 30 /var/log/ipaupgrade.log); then
        ok "ipa-server-upgrade successful"
    else
        tail -n 30 /var/log/ipaupgrade.log || true
        die "ipa-server-upgrade not successful - check /var/log/ipaupgrade.log, run 'ipa-server-upgrade' by hand if needed"
    fi
fi

# --- 4. Post-checks ---------------------------------------------------------
step "Post-checks"
ipa_running
healthcheck

need_reboot=0
if command -v needs-restarting >/dev/null; then
    needs-restarting -r >/dev/null 2>&1 || need_reboot=$?
fi

step "Done"
echo "    Backup: $backup"
echo "    Log:    $LOG"
if (( need_reboot == 1 )); then
    if (( REBOOT )); then
        echo "    Reboot needed - rebooting in 10 s. Afterwards: ipactl status; ipa-healthcheck --failures-only"
        sleep 10; systemctl reboot
    else
        echo "    Reboot needed (kernel/libraries). Afterwards: ipactl status; ipa-healthcheck --failures-only"
    fi
fi
echo "    Update the next replica only once this server runs cleanly."
