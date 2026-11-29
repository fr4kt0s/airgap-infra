#!/usr/bin/env bash
# OUTSIDE the air gap (internet side): download SCAP content, verify it and pack one bundle
# for the transfer process.
#
#   10-fetch-scap-content.sh [OUTDIR]
#
# Result in OUTDIR (default: current directory):
#   scap-bundle-<YYYY-MM-DD_HHMM>.tar          bundle for the medium
#   scap-bundle-<YYYY-MM-DD_HHMM>.tar.sha256   checksum, carried separately or on the same medium
# Bundle layout:
#   ssg/ssg-<product>-ds.xml     selected SCAP Security Guide data streams
#   remote/<file>                remote OVAL components referenced by those data streams
#   oval/<feed>.xml.bz2          OVAL vulnerability feeds
#   SOURCES.txt                  what was downloaded from where, with versions and dates
#   MANIFEST.sha256              checksums of every file in the bundle
#
# Needs: curl, unzip, sha512sum, sha256sum, tar. Settings in scap-sources.conf.

set -Eeuo pipefail

CONF="${CONF:-$(dirname "$(readlink -f "$0")")/scap-sources.conf}"
OUTDIR="${1:-$PWD}"
CURL=(curl -fsSL --retry 3 --connect-timeout 20)

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

[[ -f $CONF ]] || die "config not found: $CONF"
# shellcheck disable=SC1090
. "$CONF"
: "${SSG_VERSION:?}" "${SSG_BASE:?}" "${SSG_PRODUCTS:?}"

name="scap-bundle-$(date '+%Y-%m-%d_%H%M')"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
b="$work/$name"
mkdir -p "$b/ssg" "$b/remote" "$b/oval" "$OUTDIR"
src="$b/SOURCES.txt"
printf 'bundle: %s\ncreated: %s\nhost: %s\n\n' "$name" "$(date -u '+%FT%TZ')" "$(hostname -f 2>/dev/null || hostname)" > "$src"

# --- 1. SCAP Security Guide release, verified against its published SHA-512 --------------
zip="scap-security-guide-$SSG_VERSION.zip"
url="$SSG_BASE/v$SSG_VERSION/$zip"
log "downloading $url"
"${CURL[@]}" -o "$work/$zip" "$url"
"${CURL[@]}" -o "$work/$zip.sha512" "$url.sha512"
expected=$(awk '{print $1; exit}' "$work/$zip.sha512")
actual=$(sha512sum "$work/$zip" | awk '{print $1}')
[[ -n $expected && $expected == "$actual" ]] || die "SHA-512 mismatch for $zip"
log "SHA-512 ok for $zip"
printf 'ssg: %s\n  sha512: %s\n' "$url" "$actual" >> "$src"

unzip -q "$work/$zip" -d "$work/ssg-unpacked"
for p in $SSG_PRODUCTS; do
    f=$(find "$work/ssg-unpacked" -name "ssg-$p-ds.xml" -print -quit)
    if [[ -z $f ]]; then
        log "WARNING: no data stream ssg-$p-ds.xml in SSG $SSG_VERSION - skipped"
        printf '  missing: ssg-%s-ds.xml\n' "$p" >> "$src"
        continue
    fi
    cp "$f" "$b/ssg/"
    printf '  data stream: ssg-%s-ds.xml\n' "$p" >> "$src"
done
compgen -G "$b/ssg/*.xml" >/dev/null || die "none of the products '$SSG_PRODUCTS' found in SSG $SSG_VERSION"

# --- 2. Remote components referenced by the data streams (for oscap --local-files) -------
if [[ ${FETCH_REFERENCED:-true} == true ]]; then
    printf '\nreferenced remote components:\n' >> "$src"
    while read -r rurl; do
        [[ -n $rurl ]] || continue
        f="$b/remote/$(basename "$rurl")"
        log "downloading referenced $rurl"
        if "${CURL[@]}" -o "$f" "$rurl"; then
            printf '  %s\n' "$rurl" >> "$src"
        else
            rm -f "$f"
            log "WARNING: could not download $rurl - scans of rules that need it will report 'error'/'notchecked'"
            printf '  FAILED: %s\n' "$rurl" >> "$src"
        fi
    done < <({ grep -ohE 'xlink:href="https?://[^"]+"' "$b"/ssg/*.xml || true; } | sed -E 's/^xlink:href="//; s/"$//' | sort -u)
fi

# --- 3. OVAL vulnerability feeds ---------------------------------------------------------
printf '\noval feeds:\n' >> "$src"
for entry in "${OVAL_FEEDS[@]}"; do
    feed=${entry%%|*}; furl=${entry#*|}
    ext=xml; [[ $furl == *.bz2 ]] && ext=xml.bz2
    log "downloading OVAL feed $feed"
    if "${CURL[@]}" -o "$b/oval/$feed.$ext" "$furl"; then
        printf '  %s: %s (%s bytes)\n' "$feed" "$furl" "$(stat -c %s "$b/oval/$feed.$ext")" >> "$src"
    else
        rm -f "$b/oval/$feed.$ext"
        log "WARNING: OVAL feed $feed not available"
        printf '  FAILED: %s: %s\n' "$feed" "$furl" >> "$src"
    fi
done

# --- 4. Manifest and bundle --------------------------------------------------------------
( cd "$b" && find . -type f ! -name MANIFEST.sha256 -printf '%P\n' | sort | xargs -d '\n' sha256sum > MANIFEST.sha256 )
tar -C "$work" -cf "$OUTDIR/$name.tar" "$name"
( cd "$OUTDIR" && sha256sum "$name.tar" > "$name.tar.sha256" )
log "bundle ready: $OUTDIR/$name.tar ($(du -h "$OUTDIR/$name.tar" | cut -f1))"
log "checksum:     $(cat "$OUTDIR/$name.tar.sha256")"
log "Record the checksum in the transfer log; the import script verifies it inside."
