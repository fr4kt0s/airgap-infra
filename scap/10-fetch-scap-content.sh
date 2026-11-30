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
# Needs: curl, unzip, sha512sum, sha256sum, tar; for RPM_CONTENT also python3, gpg, rpmkeys,
# rpm2cpio and cpio (Ubuntu/Debian: apt install python3 gpg rpm cpio). Settings in scap-sources.conf.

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

# --- 1b. Data streams from signed distribution packages (e.g. Rocky Linux) ----------------
# Prints "<version-release> <location> <sha256>" for every noarch/x86_64 build of a package in
# a repository's primary.xml (any compression), newest last.
list_rpms() {
    python3 -I - "$1" "$2" <<'PY'
import bz2, gzip, lzma, sys, xml.etree.ElementTree as ET
path, name = sys.argv[1], sys.argv[2]
raw = open(path, "rb").read()
for magic, mod in ((b"\x1f\x8b", gzip), (b"\xfd7zXZ", lzma), (b"BZh", bz2)):
    if raw.startswith(magic):
        raw = mod.decompress(raw)
if raw.startswith(b"\x28\xb5\x2f\xfd"):
    sys.exit("zstd-compressed primary.xml: install python3-zstandard or use a gzip mirror")
C = "{http://linux.duke.edu/metadata/common}"
for p in ET.fromstring(raw).iter(C + "package"):
    if p.findtext(C + "name") != name or p.findtext(C + "arch") not in ("noarch", "x86_64"):
        continue
    v = p.find(C + "version")
    cs = p.find(C + "checksum")
    if cs is None or cs.get("type") != "sha256":
        continue
    print(f"{v.get('ver')}-{v.get('rel')} {p.find(C + 'location').get('href')} {cs.text}")
PY
}

for entry in "${RPM_CONTENT[@]}"; do
    IFS='|' read -r prod rurl pkg kurl kfpr pin <<<"$entry"
    : "${prod:?}" "${rurl:?}" "${pkg:?}" "${kurl:?}" "${kfpr:?}"
    r="$work/rpm-$prod"; mkdir -p "$r"
    fail() { log "WARNING: ssg-$prod-ds.xml not added: $*"; printf '\n%s from %s: FAILED: %s\n' "ssg-$prod-ds.xml" "$pkg" "$*" >> "$src"; }

    # Signing key, accepted only with the pinned fingerprint
    "${CURL[@]}" -o "$r/key" "$kurl"
    fprs=$(gpg --batch --with-colons --show-keys "$r/key" 2>/dev/null | awk -F: '$1 == "fpr" {print $10}')
    grep -qx "${kfpr^^}" <<<"${fprs^^}" || die "key $kurl does not have the fingerprint $kfpr (got: ${fprs:-none})"
    rpmkeys --dbpath "$r/db" --import "$r/key"

    # Repository metadata -> package location and SHA-256
    "${CURL[@]}" -o "$r/repomd.xml" "$rurl/repodata/repomd.xml"
    primary=$({ grep -oE '<location href="[^"]*primary\.xml[^"]*"' "$r/repomd.xml" || true; } | head -1 | sed -E 's/.*href="//; s/"$//')
    [[ -n $primary ]] || die "no primary.xml in $rurl/repodata/repomd.xml"
    "${CURL[@]}" -o "$r/primary" "$rurl/$primary"
    if ! list_rpms "$r/primary" "$pkg" | sort -V -k1,1 > "$r/list"; then
        fail "cannot read the repository metadata of $rurl"; continue
    fi
    if [[ -n $pin ]]; then
        line=$(awk -v v="$pin" '$1 == v' "$r/list" | tail -1)
    else
        line=$(tail -1 "$r/list")
    fi
    if [[ -z $line ]]; then
        fail "package $pkg${pin:+ $pin} not in $rurl"; continue
    fi
    read -r ver loc sum <<<"$line"
    log "downloading $pkg-$ver from $rurl"
    "${CURL[@]}" -o "$r/pkg.rpm" "$rurl/$loc"
    [[ $(sha256sum "$r/pkg.rpm" | awk '{print $1}') == "$sum" ]] || die "SHA-256 mismatch for $loc"
    sig=$(rpmkeys --dbpath "$r/db" --checksig "$r/pkg.rpm" 2>&1 || true)
    [[ $sig == *": digests signatures OK" ]] || die "RPM signature check failed for $loc: $sig"
    log "SHA-256 and signature ok for $pkg-$ver"

    ds="usr/share/xml/scap/ssg/content/ssg-$prod-ds.xml"
    ( cd "$r" && rpm2cpio pkg.rpm | cpio -idm --quiet "./$ds" ) || true
    if [[ ! -s $r/$ds ]]; then
        fail "$pkg-$ver does not contain /$ds; pin an older build (<version> in RPM_CONTENT)"; continue
    fi
    cp "$r/$ds" "$b/ssg/"
    printf '\nssg-%s-ds.xml from rpm: %s/%s\n  sha256: %s\n  signature: OK, key %s\n' \
        "$prod" "$rurl" "$loc" "$sum" "$kfpr" >> "$src"
done

compgen -G "$b/ssg/*.xml" >/dev/null || die "no data stream found (SSG_PRODUCTS '$SSG_PRODUCTS', RPM_CONTENT)"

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
