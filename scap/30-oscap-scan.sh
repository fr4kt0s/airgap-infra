#!/usr/bin/env bash
# On each host: fetch the current SCAP content from the internal mirror, run a compliance scan
# (XCCDF profile, optional tailoring) and a vulnerability scan (OVAL), keep the results and write
# a status file for the Checkmk local check. Never remediates.
#
#   30-oscap-scan.sh               fetch content + compliance + vulnerability scan
#   30-oscap-scan.sh --no-fetch    use the content already on the host
#   30-oscap-scan.sh --compliance  only the compliance scan
#   30-oscap-scan.sh --vuln        only the vulnerability scan
#
# Settings: /etc/scap/scan.conf (see scan.conf.example). Results: /var/lib/scap/results/<timestamp>/
# Exit code: 0 scans ran (findings are reported, not an error), 1 error.

set -Eeuo pipefail

CONF="${SCAP_CONF:-/etc/scap/scan.conf}"
# defaults, overridden by $CONF
REPO_URL="http://repo.intern.example.de/scap"
CHANNEL="production"
PROFILE=""                 # empty: default per OS (below)
TAILORING=""               # path to a tailoring file, optional
TAILORED_PROFILE=""        # profile ID inside the tailoring file
OVAL_FEED=""               # empty: default per OS
BASELINE_FAILS="/etc/scap/accepted-fails.txt"   # rule IDs accepted as deviations, one per line
KEEP=12
STATE=/var/lib/scap
# shellcheck source=/dev/null
[[ -f $CONF ]] && . "$CONF"

DO_FETCH=1; DO_COMP=1; DO_VULN=1
for a in "$@"; do
    case $a in
        --no-fetch)   DO_FETCH=0 ;;
        --compliance) DO_VULN=0 ;;
        --vuln)       DO_COMP=0 ;;
        *) sed -n '2,13p' "$0"; exit 2 ;;
    esac
done

log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; write_check 2 "scan failed: $*"; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

CONTENT="$STATE/content"
CHECKFILE="$STATE/checkmk.txt"
mkdir -p "$STATE/results" "$CONTENT"
exec 9>"$STATE/.lock"; flock -n 9 || { echo "scan already running" >&2; exit 1; }

write_check() {   # fallback status if the scan itself fails
    printf '%s "SCAP scan" - %s\n' "$1" "$2" > "$CHECKFILE.tmp" && mv "$CHECKFILE.tmp" "$CHECKFILE"
}

# --- OS detection -------------------------------------------------------------------------
. /etc/os-release
if [[ -n ${SCAP_PRODUCT:-} ]]; then
    PRODUCT=$SCAP_PRODUCT; DEF_PROFILE=""; DEF_FEED=""
    [[ -n $PROFILE && -n $OVAL_FEED ]] || die "SCAP_PRODUCT set: PROFILE and OVAL_FEED must be set too"
else
    case "$ID-${VERSION_ID%%.*}" in
        ubuntu-26) PRODUCT=ubuntu2604; DEF_PROFILE=xccdf_org.ssgproject.content_profile_cis_level2_server; DEF_FEED=ubuntu-resolute-usn ;;
        rocky-9)   PRODUCT=rl9;        DEF_PROFILE=xccdf_org.ssgproject.content_profile_cis;               DEF_FEED=rocky-9 ;;
        debian-13) PRODUCT=debian13;   DEF_PROFILE=xccdf_org.ssgproject.content_profile_standard;          DEF_FEED=debian-trixie ;;
        *) die "unsupported OS $ID $VERSION_ID - set SCAP_PRODUCT, PROFILE and OVAL_FEED in $CONF" ;;
    esac
fi
PROFILE=${PROFILE:-$DEF_PROFILE}
OVAL_FEED=${OVAL_FEED:-$DEF_FEED}

# --- 1. Fetch content from the internal mirror ---------------------------------------------
fetch() {
    local base="$REPO_URL/$CHANNEL" tmp new f want
    tmp=$(mktemp -d "$STATE/.fetch.XXXX")
    if ! curl -fsS --connect-timeout 10 -o "$tmp/MANIFEST.sha256" "$base/MANIFEST.sha256"; then
        rm -rf "$tmp"
        [[ -d $CONTENT/current ]] || die "cannot fetch $base/MANIFEST.sha256 and no local content"
        log "WARNING: mirror not reachable - scanning with the content already on this host"
        FETCH_WARN="mirror not reachable at last scan"
        return 0
    fi
    curl -fsS -o "$tmp/SOURCES.txt" "$base/SOURCES.txt" || true
    if [[ -f $CONTENT/current/MANIFEST.sha256 ]] && cmp -s "$tmp/MANIFEST.sha256" "$CONTENT/current/MANIFEST.sha256"; then
        log "content unchanged ($CHANNEL)"; rm -rf "$tmp"; return 0
    fi
    # only the files this host needs: its data stream, all remote components, its OVAL feed
    want=$(awk -v p="ssg/ssg-$PRODUCT-ds.xml" -v o="oval/$OVAL_FEED." '$2 == p || $2 ~ /^remote\// || index($2, o) == 1 {print $2}' "$tmp/MANIFEST.sha256")
    [[ -n $want ]] || { rm -rf "$tmp"; die "content for $PRODUCT/$OVAL_FEED not in channel $CHANNEL"; }
    while read -r f; do
        mkdir -p "$tmp/$(dirname "$f")"
        curl -fsS -o "$tmp/$f" "$base/$f" || { rm -rf "$tmp"; die "download failed: $f"; }
    done <<<"$want"
    ( cd "$tmp" && awk 'NR == FNR {w[$0] = 1; next} ($2 in w)' <(printf '%s\n' "$want") MANIFEST.sha256 | sha256sum --check --quiet ) \
        || { rm -rf "$tmp"; die "checksum mismatch in downloaded content"; }
    for f in "$tmp"/oval/*.bz2; do if [[ -e $f ]]; then bunzip2 -f "$f"; fi; done
    new="$CONTENT/$(date '+%Y%m%d%H%M%S')"
    mv "$tmp" "$new"
    ln -sfn "$(basename "$new")" "$CONTENT/.current.tmp" && mv -Tf "$CONTENT/.current.tmp" "$CONTENT/current"
    log "content updated from channel $CHANNEL ($(sed -n 's/^bundle: //p' "$new/SOURCES.txt" 2>/dev/null))"
    find "$CONTENT" -mindepth 1 -maxdepth 1 -type d ! -name "$(basename "$new")" -printf '%T@ %p\n' \
        | sort -rn | awk 'NR > 2 {print $2}' | xargs -r rm -rf
}
FETCH_WARN=""
(( DO_FETCH )) && fetch
C="$CONTENT/current"
[[ -d $C ]] || die "no SCAP content on this host yet (run without --no-fetch)"
DS="$C/ssg/ssg-$PRODUCT-ds.xml"

RES="$STATE/results/$(date '+%Y-%m-%d_%H%M%S')"
mkdir -p "$RES"
summary="$RES/summary.txt"
printf 'host=%s\ndate=%s\nchannel=%s\nbundle=%s\n' "$(hostname -f)" "$(date -Is)" "$CHANNEL" \
    "$(sed -n 's/^bundle: //p' "$C/SOURCES.txt" 2>/dev/null)" > "$summary"

# --- 2. Compliance scan -----------------------------------------------------------------
comp_line=""
if (( DO_COMP )); then
    [[ -f $DS ]] || die "data stream missing: $DS"
    args=(xccdf eval --local-files "$C/remote" --results-arf "$RES/arf.xml" --report "$RES/compliance.html")
    prof=$PROFILE
    if [[ -n $TAILORING ]]; then
        [[ -f $TAILORING ]] || die "tailoring file missing: $TAILORING"
        args+=(--tailoring-file "$TAILORING"); prof=${TAILORED_PROFILE:?TAILORED_PROFILE must be set with TAILORING}
    fi
    args+=(--profile "$prof" "$DS")
    log "compliance scan: profile $prof"
    rc=0; oscap "${args[@]}" > "$RES/compliance.log" 2>&1 || rc=$?
    (( rc == 0 || rc == 2 )) || { tail -n 20 "$RES/compliance.log" >&2; die "oscap xccdf eval failed (exit $rc)"; }

    # failing rule IDs: <rule-result idref="..."> ... <result>fail</result>
    awk 'match($0, /rule-result[^>]*idref="[^"]+"/) { s = substr($0, RSTART, RLENGTH); sub(/.*idref="/, "", s); sub(/"$/, "", s); id = s }
         /<([a-z0-9.-]+:)?result>fail</ { if (id != "") print id; id = "" }' "$RES/arf.xml" | sort -u > "$RES/failed-rules.txt"
    for r in pass fail notapplicable notchecked error; do
        printf 'compliance_%s=%s\n' "$r" "$(grep -cE "<([a-z0-9.-]+:)?result>$r<" "$RES/arf.xml" || true)" >> "$summary"
    done
    score=$({ grep -oE '<([a-z0-9.-]+:)?score[^>]*>[0-9.]+' "$RES/arf.xml" || true; } | sed -n '1s/.*>//p')
    printf 'compliance_score=%s\n' "${score:-0}" >> "$summary"

    unexpected=$(comm -23 "$RES/failed-rules.txt" <(if [[ -f $BASELINE_FAILS ]]; then sort -u "$BASELINE_FAILS"; fi) | wc -l)
    printf 'compliance_unaccepted_fails=%s\n' "$unexpected" >> "$summary"
    nfail=$(wc -l < "$RES/failed-rules.txt")
    st=0; ((unexpected > 0)) && st=2
    comp_line=$(printf '%s "SCAP compliance" score=%s;;;0;100|failed=%s|unaccepted=%s profile %s: %s failed rules, %s not in accepted list, score %s%%' \
        "$st" "${score:-0}" "$nfail" "$unexpected" "${prof##*profile_}" "$nfail" "$unexpected" "${score:-0}")
    log "compliance: $nfail failed rules, $unexpected not accepted, score ${score:-0}"
fi

# --- 3. Vulnerability scan (OVAL) ---------------------------------------------------------
vuln_line=""
if (( DO_VULN )); then
    feed=$(find "$C/oval" -maxdepth 1 -name "$OVAL_FEED.xml" -print -quit 2>/dev/null || true)
    if [[ -z $feed ]]; then
        vuln_line="1 \"SCAP vulnerabilities\" - OVAL feed $OVAL_FEED not in content"
        log "WARNING: OVAL feed $OVAL_FEED not available"
    else
        log "vulnerability scan: $OVAL_FEED"
        rc=0; oscap oval eval --results "$RES/oval-results.xml" --report "$RES/vulnerabilities.html" "$feed" \
            > "$RES/oval.log" 2>&1 || rc=$?
        (( rc == 0 || rc == 2 )) || { tail -n 20 "$RES/oval.log" >&2; die "oscap oval eval failed (exit $rc)"; }
        grep -E '^Definition .*: true$' "$RES/oval.log" | awk '{print $2}' | sed 's/:$//' | sort -u > "$RES/vulnerable-definitions.txt" || true
        nv=$(wc -l < "$RES/vulnerable-definitions.txt")
        printf 'vulnerable_definitions=%s\n' "$nv" >> "$summary"
        st=0; ((nv > 0)) && st=1
        vuln_line=$(printf '%s "SCAP vulnerabilities" vulnerable=%s %s definitions with a fix available upstream (feed %s)' "$st" "$nv" "$nv" "$OVAL_FEED")
        log "vulnerabilities: $nv definitions true"
    fi
fi

# --- 4. Content age and Checkmk status ----------------------------------------------------
# keep the last status of a scan type that was skipped in this run
if [[ -z $comp_line && -f $CHECKFILE ]]; then comp_line=$(grep '"SCAP compliance"' "$CHECKFILE" || true); fi
if [[ -z $vuln_line && -f $CHECKFILE ]]; then vuln_line=$(grep '"SCAP vulnerabilities"' "$CHECKFILE" || true); fi
created=$(sed -n 's/^created: //p' "$C/SOURCES.txt" 2>/dev/null || true)
created_s=$(date -d "${created:-@0}" +%s 2>/dev/null || stat -c %Y "$C/MANIFEST.sha256")
age_days=$(( ( $(date +%s) - created_s ) / 86400 ))
st=0; ((age_days > 14)) && st=1; ((age_days > 45)) && st=2
if [[ -n $FETCH_WARN && $st -lt 1 ]]; then st=1; fi
{
    [[ -n $comp_line ]] && echo "$comp_line"
    [[ -n $vuln_line ]] && echo "$vuln_line"
    printf '%s "SCAP content" age_days=%s;14;45 content bundle created %s days ago, channel %s%s\n' "$st" "$age_days" "$age_days" "$CHANNEL" "${FETCH_WARN:+, $FETCH_WARN}"
} > "$CHECKFILE.tmp"
mv "$CHECKFILE.tmp" "$CHECKFILE"
chmod -R go-rwx "$STATE/results"

# --- 5. Retention -----------------------------------------------------------------------
find "$STATE/results" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | awk -v k="$KEEP" 'NR > k' \
    | while read -r d; do rm -rf "${STATE:?}/results/$d"; done
log "results: $RES"
