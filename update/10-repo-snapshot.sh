#!/usr/bin/env bash
# Internal Rocky repository server (air-gapped side): manage snapshots and channels.
#
# Flow: MirrorHub (or another transfer) has imported the Rocky mirror into $MIRROR.
# This script freezes that state as a dated snapshot, verifies every RPM
# signature against the Rocky key and switches the channels:
#
#   testing     -> test servers check this state first
#   production  -> production servers get this state
#
# Usage (as root or as the owner of $WEBROOT):
#   10-repo-snapshot.sh create             create snapshot, verify, switch testing
#   10-repo-snapshot.sh promote [NAME]     point production at NAME (default: testing's snapshot)
#   10-repo-snapshot.sh rollback NAME      point production back at an older snapshot
#   10-repo-snapshot.sh verify NAME        re-verify a snapshot's signatures
#   10-repo-snapshot.sh list               show snapshots and channels
#
# Requires: coreutils, findutils, rpmkeys (Ubuntu/Debian: apt install rpm).

set -Eeuo pipefail

# --- Settings (override via environment variables) -------------------------
MIRROR="${MIRROR:-/srv/mirror/rocky}"            # tree maintained by the importer, contains 9/BaseOS/x86_64/os/...
WEBROOT="${WEBROOT:-/srv/www/repo/rocky}"        # path served by the web server
GPGKEYS="${GPGKEYS:-/srv/keys/RPM-GPG-KEY-Rocky-9}"   # several keys separated by spaces
RELEASES="${RELEASES:-9}"                        # e.g. "9 10"
REPOS="${REPOS:-BaseOS AppStream}"
ARCH="${ARCH:-x86_64}"
KEEP="${KEEP:-6}"                                # snapshots to keep (channel targets always kept)
# ---------------------------------------------------------------------------

SNAPDIR="$WEBROOT/snapshots"

log()  { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die()  { log "ERROR: $*" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

link_target() {   # name of the snapshot a channel points to (empty if none)
    local l="$WEBROOT/$1"
    [[ -L $l ]] && basename "$(readlink "$l")" || true
}

switch_link() {   # switch a channel to a snapshot atomically
    local channel=$1 name=$2
    [[ -d $SNAPDIR/$name ]] || die "snapshot $name does not exist"
    ln -sfn "snapshots/$name" "$WEBROOT/.$channel.tmp"
    mv -Tf "$WEBROOT/.$channel.tmp" "$WEBROOT/$channel"
    log "channel $channel -> $name"
}

check_layout() {  # repodata present for every release and repo?
    local base=$1 rel repo f
    for rel in $RELEASES; do
        for repo in $REPOS; do
            f="$base/$rel/$repo/$ARCH/os/repodata/repomd.xml"
            [[ -f $f ]] || die "missing: $f"
        done
    done
}

verify_snapshot() {
    local snap=$1 db out total bad key
    command -v rpmkeys >/dev/null || die "rpmkeys missing (apt install rpm)"
    db=$(mktemp -d)
    out=$(mktemp)
    # separate, empty RPM database: only the keys given here are trusted
    for key in $GPGKEYS; do
        [[ -f $key ]] || die "key missing: $key"
        rpmkeys --dbpath "$db" --import "$key"
    done
    log "Verifying RPM signatures in $snap ..."
    find "$snap" -type f -name '*.rpm' -print0 \
        | xargs -0 -r -n 200 -P "$(nproc)" rpmkeys --dbpath "$db" --checksig >"$out" 2>&1 || true
    total=$(grep -c '\.rpm:' "$out" || true)
    bad=$(grep -vc ': digests signatures OK$' "$out" || true)
    rm -rf "$db"
    if (( total == 0 )); then
        rm -f "$out"; die "no RPM files found"
    fi
    if (( bad > 0 )); then
        grep -v ': digests signatures OK$' "$out" | sed -n '1,20p' >&2
        log "Full list: $out"
        die "$bad of $total entries failed"
    fi
    rm -f "$out"
    log "Signatures OK: $total packages"
}

prune() {
    local keep_t keep_p n=0 s
    keep_t=$(link_target testing); keep_p=$(link_target production)
    # newest first; names sort chronologically (YYYY-MM-DD_HHMM)
    for s in $(ls -1 "$SNAPDIR" | sort -r); do
        n=$((n + 1))
        (( n <= KEEP )) && continue
        [[ $s == "$keep_t" || $s == "$keep_p" ]] && continue
        log "Removing old snapshot $s"
        rm -rf "${SNAPDIR:?}/$s"
    done
}

cmd_create() {
    local name dst
    [[ -d $MIRROR ]] || die "mirror not found: $MIRROR"
    check_layout "$MIRROR"
    mkdir -p "$SNAPDIR"
    name=$(date '+%Y-%m-%d_%H%M')
    dst="$SNAPDIR/$name"
    [[ -e $dst ]] && die "$dst already exists"

    # Hard links cost no space. Requirement: same file system, and the importer
    # replaces files (new file + rename) instead of overwriting them -
    # otherwise a later import would also change the snapshot.
    if [[ $(stat -c %d "$MIRROR") == $(stat -c %d "$WEBROOT") ]]; then
        log "Creating snapshot $name (hard links) ..."
        cp -al "$MIRROR" "$dst.part"
    else
        log "Different file system - creating snapshot $name as a full copy ..."
        cp -a "$MIRROR" "$dst.part"
    fi
    check_layout "$dst.part"
    verify_snapshot "$dst.part"
    mv "$dst.part" "$dst"
    switch_link testing "$name"
    prune
    log "Done. Update the test servers on channel 'testing', then: $0 promote"
}

cmd_promote() {
    local name=${1:-$(link_target testing)}
    [[ -n $name ]] || die "testing does not point to a snapshot"
    log "production: $(link_target production) -> $name"
    switch_link production "$name"
}

cmd_list() {
    local t p s mark
    t=$(link_target testing); p=$(link_target production)
    [[ -d $SNAPDIR ]] || { log "no snapshots yet"; return; }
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
    rollback) [[ -n ${2:-} ]] || die "snapshot name missing (see: $0 list)"; switch_link production "$2" ;;
    verify)   [[ -n ${2:-} ]] || die "snapshot name missing"; verify_snapshot "$SNAPDIR/$2" ;;
    list)     cmd_list ;;
    *)        sed -n '2,20p' "$0"; exit 2 ;;
esac
