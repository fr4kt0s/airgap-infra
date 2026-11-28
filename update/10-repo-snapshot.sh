#!/usr/bin/env bash
# Interner Rocky-Repo-Server (Air-gapped-Seite): Snapshots und Kanäle verwalten.
#
# Ablauf: MirrorHub (oder ein anderer Transfer) hat den Rocky-Mirror nach $MIRROR
# importiert. Dieses Skript friert den Stand als datierten Snapshot ein, prüft
# alle RPM-Signaturen gegen den Rocky-Schlüssel und schaltet die Kanäle um:
#
#   testing     -> den Stand prüfen die Test-Server zuerst
#   production  -> den Stand bekommen die produktiven Server
#
# Aufruf (als root oder als Besitzer von $WEBROOT):
#   10-repo-snapshot.sh create             Snapshot anlegen, prüfen, testing umschalten
#   10-repo-snapshot.sh promote [NAME]     production auf NAME (Standard: Stand von testing)
#   10-repo-snapshot.sh rollback NAME      production zurück auf einen älteren Snapshot
#   10-repo-snapshot.sh verify NAME        Signaturen eines Snapshots erneut prüfen
#   10-repo-snapshot.sh list               Snapshots und Kanäle anzeigen
#
# Benötigt: coreutils, findutils, rpmkeys (Ubuntu/Debian: apt install rpm).

set -Eeuo pipefail

# --- Einstellungen (per Umgebungsvariable überschreibbar) -------------------
MIRROR="${MIRROR:-/srv/mirror/rocky}"            # vom Importer gepflegter Baum, enthält 9/BaseOS/x86_64/os/...
WEBROOT="${WEBROOT:-/srv/www/repo/rocky}"        # vom Webserver ausgelieferter Pfad
GPGKEYS="${GPGKEYS:-/srv/keys/RPM-GPG-KEY-Rocky-9}"   # mehrere Schlüssel durch Leerzeichen getrennt
RELEASES="${RELEASES:-9}"                        # z. B. "9 10"
REPOS="${REPOS:-BaseOS AppStream}"
ARCH="${ARCH:-x86_64}"
KEEP="${KEEP:-6}"                                # so viele Snapshots behalten (Kanalziele immer)
# ---------------------------------------------------------------------------

SNAPDIR="$WEBROOT/snapshots"

log()  { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die()  { log "FEHLER: $*" >&2; exit 1; }
trap 'die "Abbruch in Zeile $LINENO"' ERR

link_target() {   # Name des Snapshots, auf den ein Kanal zeigt (leer, wenn keiner)
    local l="$WEBROOT/$1"
    [[ -L $l ]] && basename "$(readlink "$l")" || true
}

switch_link() {   # Kanal atomar auf einen Snapshot umschalten
    local channel=$1 name=$2
    [[ -d $SNAPDIR/$name ]] || die "Snapshot $name existiert nicht"
    ln -sfn "snapshots/$name" "$WEBROOT/.$channel.tmp"
    mv -Tf "$WEBROOT/.$channel.tmp" "$WEBROOT/$channel"
    log "Kanal $channel -> $name"
}

check_layout() {  # repodata für jede Version und jedes Repo vorhanden?
    local base=$1 rel repo f
    for rel in $RELEASES; do
        for repo in $REPOS; do
            f="$base/$rel/$repo/$ARCH/os/repodata/repomd.xml"
            [[ -f $f ]] || die "fehlt: $f"
        done
    done
}

verify_snapshot() {
    local snap=$1 db out total bad key
    command -v rpmkeys >/dev/null || die "rpmkeys fehlt (apt install rpm)"
    db=$(mktemp -d)
    out=$(mktemp)
    # eigene, leere RPM-Datenbank: nur die hier angegebenen Schlüssel gelten
    for key in $GPGKEYS; do
        [[ -f $key ]] || die "Schlüssel fehlt: $key"
        rpmkeys --dbpath "$db" --import "$key"
    done
    log "Prüfe RPM-Signaturen in $snap ..."
    find "$snap" -type f -name '*.rpm' -print0 \
        | xargs -0 -r -n 200 -P "$(nproc)" rpmkeys --dbpath "$db" --checksig >"$out" 2>&1 || true
    total=$(grep -c '\.rpm:' "$out" || true)
    bad=$(grep -vc ': digests signatures OK$' "$out" || true)
    rm -rf "$db"
    if (( total == 0 )); then
        rm -f "$out"; die "keine RPM-Dateien gefunden"
    fi
    if (( bad > 0 )); then
        grep -v ': digests signatures OK$' "$out" | sed -n '1,20p' >&2
        log "Vollständige Liste: $out"
        die "$bad von $total Einträgen nicht in Ordnung"
    fi
    rm -f "$out"
    log "Signaturen ok: $total Pakete"
}

prune() {
    local keep_t keep_p n=0 s
    keep_t=$(link_target testing); keep_p=$(link_target production)
    # neueste zuerst; Namen sind sortierbar (YYYY-MM-DD_HHMM)
    for s in $(ls -1 "$SNAPDIR" | sort -r); do
        n=$((n + 1))
        (( n <= KEEP )) && continue
        [[ $s == "$keep_t" || $s == "$keep_p" ]] && continue
        log "Entferne alten Snapshot $s"
        rm -rf "${SNAPDIR:?}/$s"
    done
}

cmd_create() {
    local name dst
    [[ -d $MIRROR ]] || die "Mirror nicht gefunden: $MIRROR"
    check_layout "$MIRROR"
    mkdir -p "$SNAPDIR"
    name=$(date '+%Y-%m-%d_%H%M')
    dst="$SNAPDIR/$name"
    [[ -e $dst ]] && die "$dst existiert schon"

    # Hardlinks kosten keinen Platz. Voraussetzung: gleiches Dateisystem, und der
    # Importer ersetzt Dateien (neue Datei + rename) statt sie zu überschreiben –
    # sonst würde ein späterer Import auch den Snapshot verändern.
    if [[ $(stat -c %d "$MIRROR") == $(stat -c %d "$WEBROOT") ]]; then
        log "Lege Snapshot $name an (Hardlinks) ..."
        cp -al "$MIRROR" "$dst.part"
    else
        log "Anderes Dateisystem – lege Snapshot $name als volle Kopie an ..."
        cp -a "$MIRROR" "$dst.part"
    fi
    check_layout "$dst.part"
    verify_snapshot "$dst.part"
    mv "$dst.part" "$dst"
    switch_link testing "$name"
    prune
    log "Fertig. Test-Server mit Kanal 'testing' aktualisieren, danach: $0 promote"
}

cmd_promote() {
    local name=${1:-$(link_target testing)}
    [[ -n $name ]] || die "testing zeigt auf keinen Snapshot"
    log "production: $(link_target production) -> $name"
    switch_link production "$name"
}

cmd_list() {
    local t p s mark
    t=$(link_target testing); p=$(link_target production)
    [[ -d $SNAPDIR ]] || { log "noch keine Snapshots"; return; }
    for s in $(ls -1 "$SNAPDIR" | sort -r); do
        mark=""
        [[ $s == "$t" ]] && mark+=" [testing]"
        [[ $s == "$p" ]] && mark+=" [production]"
        printf '%s%s\n' "$s" "$mark"
    done
}

case "${1:-}" in
    create)   cmd_create ;;
    promote)  cmd_promote "${2:-}" ;;
    rollback) [[ -n ${2:-} ]] || die "Snapshot-Name fehlt (siehe: $0 list)"; switch_link production "$2" ;;
    verify)   [[ -n ${2:-} ]] || die "Snapshot-Name fehlt"; verify_snapshot "$SNAPDIR/$2" ;;
    list)     cmd_list ;;
    *)        sed -n '2,20p' "$0"; exit 2 ;;
esac
