#!/usr/bin/env bash
# INSIDE the air gap, on the internal mirror server: import a SCAP bundle and manage channels.
#
#   20-import-scap-content.sh import /path/scap-bundle-<date>.tar   verify, unpack, testing -> new snapshot
#   20-import-scap-content.sh promote [NAME]                       production -> NAME (default: testing)
#   20-import-scap-content.sh rollback NAME                         production -> older snapshot
#   20-import-scap-content.sh list                                  show snapshots and channels
#
# Served by nginx as http://repo.intern.example.de/scap/<channel>/...  (SCAPROOT below).
# The .tar.sha256 file must lie next to the bundle (from the transfer medium).

set -Eeuo pipefail

SCAPROOT="${SCAPROOT:-/srv/www/repo/scap}"
KEEP="${KEEP:-8}"
SNAPDIR="$SCAPROOT/snapshots"

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

link_target() { local l="$SCAPROOT/$1"; if [[ -L $l ]]; then basename "$(readlink "$l")"; fi; }

switch_link() {
    local channel=$1 name=$2
    [[ -d $SNAPDIR/$name ]] || die "snapshot $name does not exist"
    ln -sfn "snapshots/$name" "$SCAPROOT/.$channel.tmp"
    mv -Tf "$SCAPROOT/.$channel.tmp" "$SCAPROOT/$channel"
    log "channel $channel -> $name"
}

prune() {
    local t p n=0 s
    t=$(link_target testing); p=$(link_target production)
    while read -r s; do
        n=$((n + 1))
        (( n <= KEEP )) && continue
        [[ $s == "$t" || $s == "$p" ]] && continue
        log "removing old snapshot $s"
        rm -rf "${SNAPDIR:?}/$s"
    done < <(find "$SNAPDIR" -mindepth 1 -maxdepth 1 -type d ! -name '*.part' -printf '%f\n' | sort -r)
}

cmd_import() {
    local tarball=$1 name dst
    [[ -f $tarball ]] || die "bundle not found: $tarball"
    [[ -f $tarball.sha256 ]] || die "checksum file missing: $tarball.sha256"
    ( cd "$(dirname "$tarball")" && sha256sum --check --quiet "$(basename "$tarball").sha256" ) \
        || die "bundle checksum does not match"
    log "bundle checksum ok"

    name=$(tar -tf "$tarball" | sed -n '1{s#/.*##;p}')
    [[ $name =~ ^scap-bundle-[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}$ ]] || die "unexpected bundle layout ($name)"
    # refuse absolute paths and .. in the archive
    if tar -tf "$tarball" | grep -qE '(^/|(^|/)\.\.(/|$))'; then die "unsafe paths in bundle"; fi
    mkdir -p "$SNAPDIR"
    dst="$SNAPDIR/$name"
    [[ -e $dst ]] && die "snapshot $name already imported"

    rm -rf "$dst.part"; mkdir -p "$dst.part"
    tar -xf "$tarball" -C "$dst.part" --strip-components=1 --no-same-owner --no-same-permissions
    ( cd "$dst.part" && sha256sum --check --quiet MANIFEST.sha256 ) || die "MANIFEST check failed"
    log "manifest ok: $(wc -l < "$dst.part/MANIFEST.sha256") files"
    grep -E 'missing|FAILED' "$dst.part/SOURCES.txt" | sed 's/^/    WARNING from outside: /' || true
    chmod -R a+rX "$dst.part"
    mv "$dst.part" "$dst"
    switch_link testing "$name"
    prune
    log "done. Scan one host per OS with CHANNEL=testing, compare, then: $0 promote"
}

cmd_list() {
    local t p s m
    t=$(link_target testing); p=$(link_target production)
    [[ -d $SNAPDIR ]] || { log "no snapshots yet"; return 0; }
    while read -r s; do
        m=""
        [[ $s == "$t" ]] && m+=" [testing]"
        [[ $s == "$p" ]] && m+=" [production]"
        printf '%s%s\n' "$s" "$m"
    done < <(find "$SNAPDIR" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -r)
}

case "${1:-}" in
    import)   [[ -n ${2:-} ]] || die "bundle path missing"; cmd_import "$2" ;;
    promote)  n=${2:-$(link_target testing)}; [[ -n $n ]] || die "testing points nowhere"; switch_link production "$n" ;;
    rollback) [[ -n ${2:-} ]] || die "snapshot name missing"; switch_link production "$2" ;;
    list)     cmd_list ;;
    *)        sed -n '2,11p' "$0"; exit 2 ;;
esac
