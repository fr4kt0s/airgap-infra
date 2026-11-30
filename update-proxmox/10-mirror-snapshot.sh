#!/usr/bin/env bash
# Internal APT mirror (air-gapped side): snapshots and channels for Proxmox VE / PBS / Ceph / Debian.
#
# Workflow: the content of the proxmox-offline-mirror medium has been copied to $INCOMING
# (one directory per mirror-id, each containing dists/ and pool/). This script freezes that
# state as a dated snapshot, verifies every InRelease signature with gpgv against the keyring
# listed in mirrors.conf, checks the hashes of all index files listed in InRelease, and switches
# the channels:
#
#   testing     -> one node (pve1) is updated from this first
#   production  -> all other nodes and the PBS
#
# Usage (as root or as owner of $WEBROOT):
#   10-mirror-snapshot.sh create [--deep]     snapshot $INCOMING, verify, testing -> snapshot
#   10-mirror-snapshot.sh promote [NAME]      production -> NAME (default: what testing points to)
#   10-mirror-snapshot.sh rollback NAME       production back to an older snapshot
#   10-mirror-snapshot.sh verify NAME [--deep] verify a snapshot again
#   10-mirror-snapshot.sh list                show snapshots and channels
#
# --deep additionally checks the SHA256 of every .deb listed in the Packages indexes (slow).
# Needs: coreutils, findutils, gpgv, xz-utils, gzip, awk.
# Also used for the Ubuntu / Docker CE mirrors through update-ubuntu/10-mirror-snapshot.sh.

set -Eeuo pipefail

# --- Settings (override via environment) -----------------------------------
INCOMING="${INCOMING:-/srv/mirror-incoming}"          # copied medium content: <mirror-id>/dists, pool
WEBROOT="${WEBROOT:-/srv/www/repo}"                   # served by nginx as http://repo.intern.example.de/
CONF="${CONF:-$(dirname "$(readlink -f "$0")")/mirrors.conf}"
KEEP="${KEEP:-6}"                                     # snapshots to keep (channel targets always kept)
# ---------------------------------------------------------------------------

SNAPDIR="$WEBROOT/snapshots"

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

read_conf() {     # prints "id suite keyring" lines without comments
    [[ -f $CONF ]] || die "config not found: $CONF"
    awk 'NF >= 3 && $1 !~ /^#/ {print $1, $2, $3}' "$CONF"
}

link_target() {
    local l="$WEBROOT/$1"
    if [[ -L $l ]]; then basename "$(readlink "$l")"; fi
}

switch_link() {   # atomic channel switch
    local channel=$1 name=$2
    [[ -d $SNAPDIR/$name ]] || die "snapshot $name does not exist"
    ln -sfn "snapshots/$name" "$WEBROOT/.$channel.tmp"
    mv -Tf "$WEBROOT/.$channel.tmp" "$WEBROOT/$channel"
    log "channel $channel -> $name"
}

# One Packages index per directory, best compression first (Docker CE ships no .xz).
packages_indexes() {
    find "$1" -type f \( -name Packages.xz -o -name Packages.gz -o -name Packages \) -printf '%h\n' | sort -u \
        | while read -r d; do
            for f in Packages.xz Packages.gz Packages; do
                if [[ -f $d/$f ]]; then echo "$d/$f"; break; fi
            done
        done
}

read_index() {
    case $1 in
        *.xz) xzcat "$1" ;;
        *.gz) zcat "$1" ;;
        *)    cat "$1" ;;
    esac
}

# Verify InRelease signature and the hashes of all listed index files of one mirror.
verify_mirror() {
    local base=$1 id=$2 suite=$3 keyring=$4 deep=$5
    local dists="$base/$id/dists/$suite" inrel checked=0 sum size file
    inrel="$dists/InRelease"
    [[ -f $inrel ]] || die "$id: missing $inrel"
    [[ -f $keyring ]] || die "$id: keyring not found: $keyring"
    gpgv --quiet --keyring "$keyring" "$inrel" >/dev/null 2>&1 \
        || die "$id: InRelease signature NOT valid against $keyring"

    # SHA256 section: " <sha256> <size> <path>"
    while read -r sum size file; do
        [[ -f $dists/$file ]] || continue          # Release lists optional variants
        [[ $(stat -c %s "$dists/$file") == "$size" ]] || die "$id: size mismatch $file"
        echo "$sum  $dists/$file" | sha256sum --check --quiet --status \
            || die "$id: SHA256 mismatch $file"
        checked=$((checked + 1))
    done < <(awk '/^SHA256:/ {f=1; next} /^[^ ]/ {f=0} f && NF==3 {print $1, $2, $3}' "$inrel")
    (( checked > 0 )) || die "$id: no index files from InRelease found below $dists"

    local debs=0
    if [[ $deep == 1 ]]; then
        local pk
        while read -r pk; do
            while read -r sum file; do
                [[ -f $base/$id/$file ]] || die "$id: missing package $file"
                echo "$sum  $base/$id/$file" | sha256sum --check --quiet --status \
                    || die "$id: SHA256 mismatch $file"
                debs=$((debs + 1))
            done < <(read_index "$pk" | awk '/^Filename:/ {f=$2} /^SHA256:/ {s=$2} /^$/ {if (f && s) print s, f; f=""; s=""} END {if (f && s) print s, f}')
        done < <(packages_indexes "$dists")
    fi
    local extra=""
    if [[ $deep == 1 ]]; then extra=", $debs packages ok"; fi
    log "$id: signature ok, $checked index files ok$extra"
}

verify_snapshot() {
    local dir=$1 deep=$2 id suite keyring n=0
    while read -r id suite keyring; do
        [[ -d $dir/$id ]] || die "mirror $id missing in $dir"
        verify_mirror "$dir" "$id" "$suite" "$keyring" "$deep"
        n=$((n + 1))
    done < <(read_conf)
    (( n > 0 )) || die "no mirrors configured in $CONF"
    log "snapshot verified: $n mirrors"
}

prune() {
    local keep_t keep_p n=0 s
    keep_t=$(link_target testing); keep_p=$(link_target production)
    while read -r s; do
        n=$((n + 1))
        (( n <= KEEP )) && continue
        [[ $s == "$keep_t" || $s == "$keep_p" ]] && continue
        log "removing old snapshot $s"
        rm -rf "${SNAPDIR:?}/$s"
    done < <(find "$SNAPDIR" -mindepth 1 -maxdepth 1 -type d ! -name '*.part' -printf '%f\n' | sort -r)
}

cmd_create() {
    local deep=$1 name dst prev
    [[ -d $INCOMING ]] || die "incoming directory not found: $INCOMING"
    mkdir -p "$SNAPDIR"
    name=$(date '+%Y-%m-%d_%H%M')
    dst="$SNAPDIR/$name"
    [[ -e $dst || -e $dst.part ]] && die "$dst already exists"

    # Verify the incoming copy first: nothing unverified becomes a snapshot.
    verify_snapshot "$INCOMING" "$deep"

    prev=$(find "$SNAPDIR" -mindepth 1 -maxdepth 1 -type d ! -name '*.part' -printf '%f\n' | sort -r | sed -n 1p)
    if [[ -n $prev ]] && command -v rsync >/dev/null; then
        log "creating snapshot $name (hard links to unchanged files of $prev)"
        rsync -a --delete --link-dest="$SNAPDIR/$prev" "$INCOMING/" "$dst.part/"
    else
        log "creating snapshot $name (full copy)"
        cp -a "$INCOMING/." "$dst.part/"
    fi
    verify_snapshot "$dst.part" 0                    # cheap re-check of the copy
    mv "$dst.part" "$dst"
    chmod -R a+rX "$dst"
    switch_link testing "$name"
    prune
    log "done. Update the test host(s) from channel 'testing' (${TEST_HOSTS:-pve1}), then: ${PROG:-$0} promote"
}

cmd_list() {
    local t p s mark
    t=$(link_target testing); p=$(link_target production)
    [[ -d $SNAPDIR ]] || { log "no snapshots yet"; return 0; }
    while read -r s; do
        mark=""
        [[ $s == "$t" ]] && mark+=" [testing]"
        [[ $s == "$p" ]] && mark+=" [production]"
        printf '%s%s\n' "$s" "$mark"
    done < <(find "$SNAPDIR" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -r)
}

deep=0
for a in "$@"; do [[ $a == --deep ]] && deep=1; done

case "${1:-}" in
    create)   cmd_create "$deep" ;;
    promote)  name=${2:-}; [[ $name == --* ]] && name=""
              name=${name:-$(link_target testing)}
              [[ -n $name ]] || die "testing does not point to a snapshot"
              log "production: $(link_target production) -> $name"
              switch_link production "$name" ;;
    rollback) [[ -n ${2:-} ]] || die "snapshot name missing (see: $0 list)"; switch_link production "$2" ;;
    verify)   [[ -n ${2:-} && ${2:-} != --* ]] || die "snapshot name missing"
              verify_snapshot "$SNAPDIR/$2" "$deep" ;;
    list)     cmd_list ;;
    *)        sed -n '2,22p' "$0"; exit 2 ;;
esac
