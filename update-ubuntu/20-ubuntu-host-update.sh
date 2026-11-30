#!/usr/bin/env bash
# Update ONE Ubuntu 26.04 host from the internal mirror. Run on the host itself, as root,
# in a maintenance window. Test host first (channel 'testing'), production hosts after promote.
#
#   20-ubuntu-host-update.sh --check               pre-checks and pending updates only, no changes
#   20-ubuntu-host-update.sh                       update; stops before a needed reboot
#   20-ubuntu-host-update.sh --reboot              reboot if needed and run the post-checks after boot
#   20-ubuntu-host-update.sh --keep-runtime        hold the container runtime packages for this run
#   20-ubuntu-host-update.sh --force               continue despite warnings (mixed channels, failed units)
#   20-ubuntu-host-update.sh --resume              post-checks after a reboot (called by the resume unit)
#   20-ubuntu-host-update.sh --set-channel CH      point the internal APT sources at testing|production, then exit
#
# Steps: pre-checks -> pending updates -> optional PRE_HOOK (e.g. application backup)
#        -> apt-get dist-upgrade -> reboot if needed -> post-checks (units, containers, auditd)
# Log: /var/log/ubuntu-airgap-update/<timestamp>.log

set -Eeuo pipefail

# --- Settings (override via environment) -----------------------------------
REPO_URL="${REPO_URL:-http://repo.intern.example.de}"   # internal mirror, channel is the first path element
SVC_USER="${SVC_USER:-svc-apps}"                        # owner of rootless containers (variants 7A/7C)
PRE_HOOK="${PRE_HOOK:-}"                                # executable run before the upgrade, e.g. backup script
MIN_FREE_MB="${MIN_FREE_MB:-1024}"                      # free space needed on / and /var
MIN_FREE_BOOT_MB="${MIN_FREE_BOOT_MB:-150}"             # free space needed on /boot (new kernel + initrd)
BOOT_TIMEOUT="${BOOT_TIMEOUT:-600}"                     # s to wait for the system to finish starting
APT_ETC="${APT_ETC:-/etc/apt}"                         # APT configuration directory (sources)
RUNTIME_PKGS="${RUNTIME_PKGS:-podman crun conmon netavark aardvark-dns passt docker.io docker-ce docker-ce-cli docker-ce-rootless-extras containerd containerd.io runc docker-compose-v2 docker-compose-plugin docker-buildx-plugin}"
# ---------------------------------------------------------------------------

LOGDIR=/var/log/ubuntu-airgap-update
STATE_DIR=/var/lib/ubuntu-airgap-update
STATE="$STATE_DIR/state"
UNIT=ubuntu-airgap-update-resume.service
SELF=$(readlink -f "$0")
HOST=$(hostname -s)

CHECK_ONLY=0; REBOOT=0; FORCE=0; RESUME=0; KEEP_RUNTIME=0; SET_CHANNEL=""
while (( $# )); do
    case $1 in
        --check)        CHECK_ONLY=1 ;;
        --reboot)       REBOOT=1 ;;
        --force)        FORCE=1 ;;
        --resume)       RESUME=1 ;;
        --keep-runtime) KEEP_RUNTIME=1 ;;
        --set-channel)  SET_CHANNEL=${2:?channel missing (testing|production)}; shift ;;
        *) sed -n '2,15p' "$0"; exit 2 ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
# shellcheck disable=SC1091
[[ -r /etc/os-release ]] && . /etc/os-release
[[ ${ID:-} == ubuntu ]] || { echo "Not an Ubuntu host." >&2; exit 1; }

source_files() {   # APT source files that exist
    local f
    for f in "$APT_ETC"/sources.list "$APT_ETC"/sources.list.d/*.sources "$APT_ETC"/sources.list.d/*.list; do
        [[ -f $f ]] && echo "$f"
    done
    return 0
}

repo_uris() {      # every repository URI from deb822 and one-line sources, one per line
    local f
    while read -r f; do
        if [[ $f == *.sources ]]; then
            awk 'tolower($1) == "uris:" {for (i = 2; i <= NF; i++) print $i}' "$f"
        else
            awk '$1 ~ /^deb(-src)?$/ {for (i = 2; i <= NF; i++) if ($i ~ /^[a-z+]+:\/\//) {print $i; break}}' "$f"
        fi
    done < <(source_files)
}

channels() {       # channels used by the internal sources (sorted, unique)
    repo_uris | awk -v r="$REPO_URL/" 'index($0, r) == 1 {s = substr($0, length(r) + 1); sub(/\/.*/, "", s); print s}' | sort -u
}

# --- Switch channel ------------------------------------------------------------
if [[ -n $SET_CHANNEL ]]; then
    [[ $SET_CHANNEL == testing || $SET_CHANNEL == production ]] || { echo "Channel must be testing or production." >&2; exit 2; }
    n=0
    while read -r f; do
        grep -qF "$REPO_URL/" "$f" || continue
        cp -p "$f" "$f.bak"
        sed -E -i "s#(${REPO_URL//./\\.}/)(testing|production)/#\\1$SET_CHANNEL/#g" "$f"
        echo "    $f -> $SET_CHANNEL"
        n=$((n + 1))
    done < <(source_files)
    (( n > 0 )) || { echo "No source file points at $REPO_URL." >&2; exit 1; }
    echo "Channel now: $(channels | paste -sd ' ')"
    exit 0
fi

mkdir -p "$LOGDIR" "$STATE_DIR"
suffix=""; if (( RESUME )); then suffix="-resume"; fi
LOG="$LOGDIR/$(date '+%Y-%m-%d_%H%M%S')$suffix.log"
exec > >(tee -a "$LOG") 2>&1

exec 9>/run/ubuntu-airgap-update.lock
flock -n 9 || { echo "Already running." >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*"; }
die()  { printf '\nERROR: %s\nLog: %s\n' "$*" "$LOG" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

held_by_us=()
unhold() {
    if (( ${#held_by_us[@]} )); then
        apt-mark unhold "${held_by_us[@]}" >/dev/null || true
        echo "    released hold on: ${held_by_us[*]}"
        held_by_us=()
    fi
}
trap unhold EXIT

reboot_needed() {
    [[ -f /run/reboot-required ]] && return 0
    local newest
    newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V | sed -n '$p')
    [[ -n $newest && $newest != "$(uname -r)" ]]
}

free_mb() { df -Pm "$1" 2>/dev/null | awk 'NR == 2 {print $4}'; }

installed_runtime() {   # runtime packages that are installed
    local p
    for p in $RUNTIME_PKGS; do
        dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^ii' && echo "$p"
    done
    return 0
}

failed_units() {        # system units plus the rootless container user's units
    systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print "system: " $1}'
    if id "$SVC_USER" >/dev/null 2>&1 && [[ -d /run/user/$(id -u "$SVC_USER") ]]; then
        systemctl --user -M "$SVC_USER@" list-units --state=failed --no-legend --plain 2>/dev/null \
            | awk -v u="$SVC_USER" '{print u ": " $1}'
    fi
    return 0
}

post_checks() {
    local i st bad=0 f
    step "Waiting for the system to finish starting"
    for (( i = 0; i < BOOT_TIMEOUT; i += 10 )); do
        st=$(systemctl is-system-running 2>/dev/null || true)
        [[ $st == starting || $st == initializing ]] || break
        sleep 10
    done
    st=$(systemctl is-system-running 2>/dev/null || true)
    if [[ $st == running ]]; then ok "system running"; else warn "system state: ${st:-unknown}"; bad=1; fi

    f=$(failed_units)
    if [[ -n $f ]]; then warn "failed units:"; printf '%s\n' "$f" | sed 's/^/      /'; bad=1
    else ok "no failed units"; fi

    if command -v docker >/dev/null && systemctl is-active --quiet docker 2>/dev/null; then
        f=$(docker ps -a --filter status=restarting --filter status=exited --filter status=dead \
                --format '{{.Names}} ({{.Status}})' 2>/dev/null || true)
        if [[ -n $f ]]; then warn "Docker containers not running:"; printf '%s\n' "$f" | sed 's/^/      /'; bad=1
        else ok "Docker containers running: $( { docker ps -q 2>/dev/null || true; } | wc -l)"; fi
    fi

    if command -v auditctl >/dev/null && grep -qsx -- '-e 2' /etc/audit/rules.d/*.rules; then
        if auditctl -s 2>/dev/null | grep -q '^enabled 2'; then ok "auditd rules immutable (enabled 2)"
        else warn "auditd not in immutable mode (expected 'enabled 2' after boot)"; bad=1; fi
    fi

    reboot_needed && { warn "a reboot is still pending"; bad=1; }
    rm -f "$STATE"
    step "Kernel $(uname -r), channel(s): $(channels | paste -sd ' ')"
    if (( bad )); then die "post-checks found problems on $HOST - see above"; fi
    step "Done on $HOST. Log: $LOG"
}

# --- Resume after reboot -------------------------------------------------------
if (( RESUME )); then
    systemctl disable "$UNIT" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$UNIT"; systemctl daemon-reload
    [[ -f $STATE ]] || die "no saved state in $STATE - nothing to resume"
    step "Resuming on $HOST after reboot"
    post_checks
    exit 0
fi

[[ -f $STATE ]] && die "a previous run did not finish ($STATE exists) - run with --resume or remove it by hand"

# --- 1. Pre-checks ---------------------------------------------------------------
step "Pre-checks on $HOST ($PRETTY_NAME)"

foreign=$(repo_uris | grep -vF "$REPO_URL/" | sort -u || true)
[[ -z $foreign ]] || die "sources point outside the internal mirror: $(paste -sd ' ' <<<"$foreign")"
ch=$(channels)
[[ -n $ch ]] || die "no APT source points at $REPO_URL"
if (( $(wc -l <<<"$ch") > 1 )); then
    (( FORCE )) || die "mixed channels in the APT sources: $(paste -sd ' ' <<<"$ch") (use --set-channel)"
    warn "mixed channels: $(paste -sd ' ' <<<"$ch") - continuing because of --force"
else
    ok "all sources on channel '$ch'"
fi

audit=$(dpkg --audit 2>&1 || true)
[[ -z $audit ]] || { printf '%s\n' "$audit"; die "dpkg reports unfinished or broken packages (dpkg --configure -a?)"; }
ok "dpkg state clean"

for m in / /var /boot; do
    need=$MIN_FREE_MB; [[ $m == /boot ]] && need=$MIN_FREE_BOOT_MB
    free=$(free_mb "$m"); [[ -n $free ]] || continue
    (( free >= need )) || die "only ${free} MB free on $m (need $need MB; on /boot: apt autoremove --purge old kernels)"
    ok "$m: ${free} MB free"
done

before=$(failed_units)
if [[ -n $before ]]; then
    warn "units already failed before the update:"; printf '%s\n' "$before" | sed 's/^/      /'
    (( FORCE )) || (( CHECK_ONLY )) || die "fix the failed units first or use --force"
fi

step "Refreshing package lists from the internal mirror"
apt-get update -q || die "apt-get update failed (mirror reachable? channel correct? snapshot verified?)"

step "Pending updates"
pending=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade | awk '/^Inst / {sub(/^Inst /, ""); print}')
if [[ -z $pending ]]; then
    ok "no updates - nothing to do"
    exit 0
fi
printf '%s\n' "$pending" | sed 's/^/    /'
printf '    %s package(s)\n' "$(printf '%s\n' "$pending" | wc -l)"

rt=$(installed_runtime)
rt_pending=""
if [[ -n $rt ]]; then
    rt_pending=$(awk '{print $1}' <<<"$pending" | grep -xF -f <(printf '%s\n' "$rt") || true)
fi
if [[ -n $rt_pending ]]; then
    if (( KEEP_RUNTIME )); then
        ok "container runtime kept back (--keep-runtime): $(paste -sd ' ' <<<"$rt_pending")"
    else
        warn "container runtime is updated, containers will restart: $(paste -sd ' ' <<<"$rt_pending")"
    fi
fi
held=$(apt-mark showhold)
[[ -z $held ]] || ok "already on hold (unchanged): $(paste -sd ' ' <<<"$held")"

(( CHECK_ONLY )) && { step "Check only (--check) - nothing changed"; exit 0; }

# --- 2. Pre-hook -------------------------------------------------------------------
if [[ -n $PRE_HOOK ]]; then
    step "Running pre-hook $PRE_HOOK"
    [[ -x $PRE_HOOK ]] || die "PRE_HOOK $PRE_HOOK is not executable"
    "$PRE_HOOK" || die "pre-hook failed - nothing was updated"
    ok "pre-hook finished"
fi

# --- 3. Update -----------------------------------------------------------------------
if (( KEEP_RUNTIME )) && [[ -n $rt ]]; then
    while read -r p; do
        grep -qx "$p" <<<"$held" && continue
        apt-mark hold "$p" >/dev/null
        held_by_us+=("$p")
    done <<<"$rt"
fi

printf 'STARTED=%s\n' "$(date -Is)" > "$STATE"
step "Upgrading packages"
DEBIAN_FRONTEND=noninteractive apt-get -y -q -o DPkg::Lock::Timeout=600 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
ok "packages upgraded"
unhold

if reboot_needed; then
    if (( REBOOT )); then
        step "Reboot needed - rebooting; post-checks run automatically after boot ($UNIT)"
        cat > "/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=Finish ubuntu-airgap-update after reboot
After=network-online.target
Wants=network-online.target

[Service]
# exec, not oneshot: boot must be able to finish while the post-checks wait for it
Type=exec
ExecStart=$SELF --resume

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$UNIT" >/dev/null
        sleep 5
        systemctl reboot
        exit 0
    fi
    step "Reboot needed (new kernel or libraries)."
    echo "    Reboot in the maintenance window, then run: $SELF --resume"
    exit 0
fi

post_checks
