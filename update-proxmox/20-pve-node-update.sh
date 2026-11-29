#!/usr/bin/env bash
# Rolling update of ONE Proxmox VE node from the internal mirror. Run on the node itself, as root.
# Update nodes one after another, never in parallel.
#
#   20-pve-node-update.sh --check                pre-checks and pending updates only, no changes
#   20-pve-node-update.sh                        update; stops before a needed reboot
#   20-pve-node-update.sh --reboot               reboot if needed and finish automatically after boot
#   20-pve-node-update.sh --migrate-to pve2      migrate running non-HA guests to pve2 first
#   20-pve-node-update.sh --force                continue despite non-critical warnings (HEALTH_WARN)
#   20-pve-node-update.sh --resume               finish after a reboot (called by the resume unit)
#
# Steps: pre-checks -> HA maintenance mode -> guests off the node -> ceph noout -> apt dist-upgrade
#        -> reboot if needed -> wait for quorum and Ceph -> unset noout -> leave maintenance -> checks
# Log: /var/log/pve-airgap-update/<timestamp>.log

set -Eeuo pipefail

STATE_DIR=/var/lib/pve-airgap-update
STATE="$STATE_DIR/state"
LOGDIR=/var/log/pve-airgap-update
UNIT=pve-airgap-update-resume.service
MAINT_TIMEOUT="${MAINT_TIMEOUT:-1800}"        # s to wait for HA resources to leave the node
CEPH_TIMEOUT="${CEPH_TIMEOUT:-3600}"          # s to wait for Ceph after the update
NODE=$(hostname -s)
SELF=$(readlink -f "$0")

CHECK_ONLY=0; REBOOT=0; FORCE=0; RESUME=0; MIGRATE_TO=""
while (( $# )); do
    case $1 in
        --check)      CHECK_ONLY=1 ;;
        --reboot)     REBOOT=1 ;;
        --force)      FORCE=1 ;;
        --resume)     RESUME=1 ;;
        --migrate-to) MIGRATE_TO=${2:?node name missing}; shift ;;
        *) sed -n '2,15p' "$0"; exit 2 ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
command -v pveversion >/dev/null || { echo "Not a Proxmox VE node." >&2; exit 1; }
mkdir -p "$LOGDIR" "$STATE_DIR"
suffix=""; if (( RESUME )); then suffix="-resume"; fi
LOG="$LOGDIR/$(date '+%Y-%m-%d_%H%M%S')$suffix.log"
exec > >(tee -a "$LOG") 2>&1

exec 9>/run/pve-airgap-update.lock
flock -n 9 || { echo "Already running." >&2; exit 1; }

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*"; }
die()  { printf '\nERROR: %s\nLog: %s\nNode may still be in maintenance mode / Ceph noout set - check before continuing.\n' "$*" "$LOG" >&2; exit 1; }
trap 'die "aborted at line $LINENO"' ERR

has_ceph() { [[ -f /etc/pve/ceph.conf ]] && command -v ceph >/dev/null; }

quorate() { pvecm status 2>/dev/null | grep -Eq '^Quorate:[[:space:]]+Yes'; }

wait_quorum() {
    local i
    for (( i = 0; i < 60; i++ )); do quorate && return 0; sleep 10; done
    return 1
}

ceph_health() { { ceph health 2>/dev/null || true; } | awk 'NR == 1 {print $1}'; }

osds_all_up() {   # "12 osds: 12 up (since 2h), 12 in (since 5d); epoch: e123"
    { ceph osd stat 2>/dev/null || true; } | awk 'NR == 1 {
        for (i = 1; i <= NF; i++) { if ($(i+1) ~ /^osds/) t=$i; if ($(i+1) ~ /^up/) u=$i; if ($(i+1) ~ /^in/) n=$i } }
        END { exit !(t != "" && t == u && t == n) }'
}

ha_on_node() {    # number of HA services currently placed on this node
    { ha-manager status 2>/dev/null || true; } | awk -v n="$NODE" '$1 == "service" && $3 ~ "^\\(" n "," {c++} END {print c+0}'
}

ha_sids() { { ha-manager status 2>/dev/null || true; } | awk '$1 == "service" {print $2}'; }

running_non_ha() {   # prints "vm 101" / "ct 102" for running guests not managed by HA
    local ha id
    ha=$(ha_sids)
    while read -r id; do
        grep -qx "vm:$id" <<<"$ha" || echo "vm $id"
    done < <({ qm list 2>/dev/null || true; } | awk 'NR > 1 && $3 == "running" {print $1}')
    while read -r id; do
        grep -qx "ct:$id" <<<"$ha" || echo "ct $id"
    done < <({ pct list 2>/dev/null || true; } | awk 'NR > 1 && $2 == "running" {print $1}')
}

reboot_needed() {
    [[ -f /run/reboot-required ]] && return 0
    local newest
    newest=$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V | sed -n '$p')
    [[ -n $newest && $newest != "$(uname -r)" ]]
}

save_state() { printf 'NOOUT=%s\nMAINT=%s\n' "$1" "$2" > "$STATE"; }

finish() {   # common tail: wait for cluster/Ceph, undo noout and maintenance, checks
    local noout=$1 maint=$2 i h
    step "Waiting for quorum"
    wait_quorum || die "cluster not quorate after 10 minutes"
    ok "quorate"

    if has_ceph; then
        step "Waiting for all Ceph OSDs to be up and in"
        for (( i = 0; i < CEPH_TIMEOUT; i += 15 )); do osds_all_up && break; sleep 15; done
        osds_all_up || die "not all OSDs up/in after ${CEPH_TIMEOUT}s"
        ok "all OSDs up and in"
        if [[ $noout == 1 ]]; then ceph osd unset noout >/dev/null; ok "noout unset"; fi
        step "Waiting for HEALTH_OK"
        for (( i = 0; i < CEPH_TIMEOUT; i += 15 )); do
            h=$(ceph_health); [[ $h == HEALTH_OK ]] && break; sleep 15
        done
        h=$(ceph_health)
        if [[ $h != HEALTH_OK ]]; then
            ceph health detail || true
            (( FORCE )) || die "Ceph is $h after ${CEPH_TIMEOUT}s"
            warn "Ceph is $h - continuing because of --force"
        else
            ok "HEALTH_OK"
        fi
    fi

    if [[ $maint == 1 ]]; then
        ha-manager crm-command node-maintenance disable "$NODE"
        ok "maintenance mode disabled"
    fi
    rm -f "$STATE"

    step "Post-checks"
    pveversion | sed 's/^/    /'
    quorate && ok "quorate"
    step "Done on $NODE. Log: $LOG"
    echo "    Next node only after this one is clean (and after the 'testing' period for pve1)."
}

# --- Resume after reboot -----------------------------------------------------
if (( RESUME )); then
    systemctl disable "$UNIT" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$UNIT"; systemctl daemon-reload
    [[ -f $STATE ]] || die "no saved state in $STATE - nothing to resume"
    # shellcheck disable=SC1090
    . "$STATE"
    step "Resuming on $NODE after reboot (running kernel $(uname -r))"
    finish "${NOOUT:-0}" "${MAINT:-0}"
    exit 0
fi

[[ -f $STATE ]] && die "a previous run did not finish ($STATE exists) - run with --resume or clean up by hand"

# --- 1. Pre-checks -------------------------------------------------------------
step "Pre-checks on $NODE"
quorate || die "cluster is not quorate"
ok "quorate"

nodes=$(pvesh get /nodes --output-format text --noborder --noheader 2>/dev/null || true)
[[ -n $nodes ]] || die "cannot list cluster nodes (pvesh get /nodes)"
offnodes=$(awk '/offline/ {print $1}' <<<"$nodes")
[[ -z $offnodes ]] || die "nodes offline: $offnodes"
ok "all $(wc -l <<<"$nodes") nodes online"

if corosync-cfgtool -s 2>/dev/null | grep -qi 'disconnected'; then
    corosync-cfgtool -s || true
    (( FORCE )) || die "a corosync link is disconnected"
    warn "corosync link disconnected - continuing because of --force"
else
    ok "corosync links connected"
fi

if has_ceph; then
    h=$(ceph_health)
    case $h in
        HEALTH_OK)   ok "Ceph HEALTH_OK" ;;
        HEALTH_WARN) ceph health detail || true
                     (( FORCE )) || die "Ceph HEALTH_WARN - fix first or use --force"
                     warn "Ceph HEALTH_WARN - continuing because of --force" ;;
        *)           die "Ceph is ${h:-unreachable}" ;;
    esac
fi

active=$( { pvesh get "/nodes/$NODE/tasks" --source active --output-format text --noborder --noheader 2>/dev/null || true; } | awk 'NF' | wc -l)
(( active == 0 )) || { pvesh get "/nodes/$NODE/tasks" --source active || true; die "$active active task(s) on $NODE (backup/migration?)"; }
ok "no active tasks on $NODE"

step "Refreshing package lists from the internal mirror"
apt-get update -q || die "apt-get update failed (mirror reachable? channel correct?)"
grep -rhs '^URIs:' /etc/apt/sources.list.d/*.sources | sort -u | sed 's/^/    /'

step "Pending updates"
pending=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade | awk '/^Inst / {sub(/^Inst /, ""); print}')
if [[ -z $pending ]]; then
    ok "no updates - nothing to do"
    exit 0
fi
printf '%s\n' "$pending" | sed 's/^/    /'
printf '    %s package(s)\n' "$(printf '%s\n' "$pending" | wc -l)"

nonha=$(running_non_ha)
if [[ -n $nonha ]]; then
    warn "running guests not managed by HA:"; printf '%s\n' "$nonha" | sed 's/^/      /'
    [[ -n $MIGRATE_TO ]] || warn "they must be migrated or shut down before the update (--migrate-to NODE)"
fi

(( CHECK_ONLY )) && { step "Check only (--check) - nothing changed"; exit 0; }
[[ -z $nonha || -n $MIGRATE_TO ]] || die "running non-HA guests on $NODE - migrate them or use --migrate-to NODE"

# --- 2. Empty the node -----------------------------------------------------------
step "Enabling HA maintenance mode"
ha-manager crm-command node-maintenance enable "$NODE"
maint=1
for (( i = 0; i < MAINT_TIMEOUT; i += 10 )); do
    (( $(ha_on_node) == 0 )) && break
    sleep 10
done
(( $(ha_on_node) == 0 )) || die "HA resources still on $NODE after ${MAINT_TIMEOUT}s"
ok "no HA resources left on $NODE"

if [[ -n $nonha ]]; then
    step "Migrating non-HA guests to $MIGRATE_TO"
    while read -r type id; do
        if [[ $type == vm ]]; then
            qm migrate "$id" "$MIGRATE_TO" --online || die "migration of VM $id failed"
        else
            pct migrate "$id" "$MIGRATE_TO" --restart || die "migration of CT $id failed"
        fi
        ok "$type $id -> $MIGRATE_TO"
    done <<<"$nonha"
fi

noout=0
if has_ceph; then
    ceph osd set noout >/dev/null
    noout=1
    ok "Ceph noout set"
fi
save_state "$noout" "$maint"

# --- 3. Update -------------------------------------------------------------------
step "Upgrading packages"
DEBIAN_FRONTEND=noninteractive apt-get -y -q \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold dist-upgrade
ok "packages upgraded"

if reboot_needed; then
    if (( REBOOT )); then
        step "Reboot needed - rebooting; the run finishes automatically after boot ($UNIT)"
        cat > "/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=Finish pve-airgap-update after reboot
After=pve-cluster.service corosync.service pve-ha-lrm.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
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
    step "Reboot needed (new kernel or libraries). Node stays in maintenance mode, noout stays set."
    echo "    Reboot now, then run: $SELF --resume"
    exit 0
fi

finish "$noout" "$maint"
