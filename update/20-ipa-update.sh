#!/usr/bin/env bash
# FreeIPA-Server aus dem internen Repository aktualisieren – EIN Server pro Lauf.
# Replikate nacheinander aktualisieren, nie gleichzeitig.
#
# Aufruf als root auf dem IPA-Server:
#   20-ipa-update.sh            Vorprüfung, Backup, Update, Nachprüfung
#   20-ipa-update.sh --check    nur Vorprüfung und anstehende Updates anzeigen
#   20-ipa-update.sh --reboot   am Ende neu starten, falls nötig
#   20-ipa-update.sh --force    trotz Healthcheck-Befunden weitermachen (bewusst!)
#
# Log: /var/log/ipa-airgap-update/<Zeitstempel>.log

set -Eeuo pipefail

REPOS="${REPOS:-intern-*}"                       # nur die internen Repos verwenden
BACKUP_DIR=/var/lib/ipa/backup
MIN_BACKUP_FREE_GB="${MIN_BACKUP_FREE_GB:-5}"
MAX_OFFSET_S="${MAX_OFFSET_S:-1}"                # Zeitabweichung, ab der abgebrochen wird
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

[[ $EUID -eq 0 ]] || { echo "Bitte als root ausführen." >&2; exit 1; }
mkdir -p "$LOGDIR"
LOG="$LOGDIR/$(date '+%Y-%m-%d_%H%M%S').log"
exec > >(tee -a "$LOG") 2>&1

exec 9>/run/ipa-airgap-update.lock
flock -n 9 || { echo "Läuft bereits." >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNUNG: %s\n' "$*"; }
die()  { printf '\nFEHLER: %s\nLog: %s\n' "$*" "$LOG" >&2; exit 1; }
trap 'die "Abbruch in Zeile $LINENO"' ERR

DNF=(dnf --disablerepo='*' --enablerepo="$REPOS")
PKGS=(ipa-server 389-ds-base pki-ca krb5-server sssd bind)
versions() { rpm -q "${PKGS[@]}" 2>/dev/null | grep -v 'not installed' || true; }

healthcheck() {
    if ! command -v ipa-healthcheck >/dev/null; then
        warn "ipa-healthcheck nicht installiert (dnf install ipa-healthcheck)"
        return 0
    fi
    local rc=0
    ipa-healthcheck --failures-only --output-type human || rc=$?
    if (( rc != 0 )); then
        (( FORCE )) && { warn "Healthcheck meldet Fehler – wegen --force weiter"; return 0; }
        die "Healthcheck meldet Fehler (Details oben). Erst beheben oder bewusst --force."
    fi
    ok "Healthcheck ohne Befund"
}

ipa_running() {   # bis zu 5 Minuten warten, bis alle Dienste laufen
    local i
    for i in {1..10}; do
        ipactl status >/dev/null 2>&1 && { ok "alle IPA-Dienste laufen"; return 0; }
        sleep 30
    done
    ipactl status || true
    die "IPA-Dienste laufen nicht vollständig"
}

# --- 1. Vorprüfung ----------------------------------------------------------
step "Vorprüfung auf $(hostname -f)"
command -v ipactl >/dev/null && rpm -q ipa-server >/dev/null || die "kein FreeIPA-Server"
ok "Kanal: $(cat /etc/dnf/vars/repochannel 2>/dev/null || echo 'nicht gesetzt!')"

leap=$(chronyc -n tracking | awk -F': ' '/^Leap status/ {print $2}')
offset=$(chronyc -n tracking | awk '/^System time/ {print $4}')
[[ $leap == Normal ]] || die "Zeit nicht synchron (chrony Leap status: $leap)"
awk -v o="$offset" -v m="$MAX_OFFSET_S" 'BEGIN { exit !(o <= m) }' \
    || die "Zeitabweichung ${offset}s > ${MAX_OFFSET_S}s – Kerberos-Risiko"
ok "Zeit synchron (Abweichung ${offset}s)"

ipactl status >/dev/null 2>&1 || { ipactl status || true; die "nicht alle IPA-Dienste laufen"; }
ok "alle IPA-Dienste laufen"

healthcheck

step "Anstehende Updates aus $REPOS"
rc=0
updates=$("${DNF[@]}" -q --refresh check-update) || rc=$?
case $rc in
    0)   ok "System ist aktuell – nichts zu tun"; exit 0 ;;
    100) printf '%s\n' "$updates" | sed '/^$/d' ;;
    *)   die "dnf check-update fehlgeschlagen (Repo erreichbar? Kanal richtig?)" ;;
esac
step "Davon IPA-relevant"
printf '%s\n' "$updates" \
    | grep -E '^(ipa|python3-ipa|389-ds|pki-|krb5|sssd|bind|certmonger|httpd|mod_|slapi|samba|nss|openldap)' \
    || echo "    (keine)"

(( CHECK_ONLY )) && { step "Nur Prüfung (--check) – keine Änderungen"; exit 0; }

# --- 2. Backup --------------------------------------------------------------
step "Backup (ipa-backup stoppt IPA auf diesem Server für einige Minuten)"
free_gb=$(df -BG --output=avail "$BACKUP_DIR" | tail -1 | tr -dc '0-9')
(( free_gb >= MIN_BACKUP_FREE_GB )) || die "nur ${free_gb} GB frei in $BACKUP_DIR"
ipa-backup
backup=$(ls -1dt "$BACKUP_DIR"/ipa-full-* | sed -n 1p)
ok "Backup: $backup"
warn "Backup zusätzlich vom Server wegkopieren (enthält Schlüssel – geschützt ablegen!)"
ipa_running

# --- 3. Update --------------------------------------------------------------
step "Versionen vorher"
before=$(versions); printf '%s\n' "$before"

step "Update"
"${DNF[@]}" -y upgrade

after=$(versions)
step "Versionen nachher"; printf '%s\n' "$after"

if [[ $(grep '^ipa-server-' <<<"$before") != $(grep '^ipa-server-' <<<"$after") ]]; then
    step "ipa-server-upgrade (läuft automatisch mit dem Paket)"
    if grep -q 'The ipa-server-upgrade command was successful' < <(tail -n 30 /var/log/ipaupgrade.log); then
        ok "ipa-server-upgrade erfolgreich"
    else
        tail -n 30 /var/log/ipaupgrade.log || true
        die "ipa-server-upgrade nicht erfolgreich – /var/log/ipaupgrade.log prüfen, ggf. 'ipa-server-upgrade' von Hand"
    fi
fi

# --- 4. Nachprüfung ---------------------------------------------------------
step "Nachprüfung"
ipa_running
healthcheck

need_reboot=0
if command -v needs-restarting >/dev/null; then
    needs-restarting -r >/dev/null 2>&1 || need_reboot=$?
fi

step "Fertig"
echo "    Backup: $backup"
echo "    Log:    $LOG"
if (( need_reboot == 1 )); then
    if (( REBOOT )); then
        echo "    Neustart nötig – starte in 10 s neu. Danach: ipactl status; ipa-healthcheck --failures-only"
        sleep 10; systemctl reboot
    else
        echo "    Neustart nötig (Kernel/Bibliotheken). Danach: ipactl status; ipa-healthcheck --failures-only"
    fi
fi
echo "    Nächstes Replikat erst aktualisieren, wenn dieser Server sauber läuft."
