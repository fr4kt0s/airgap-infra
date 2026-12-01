#!/usr/bin/env bash
# Build the unattended installation (Ubuntu autoinstall) for a jump host from one config file.
# Runs on an admin workstation; needs only bash, coreutils, tar, gzip, base64 and, for the seed ISO,
# one of cloud-localds, xorriso or genisoimage. No FreeIPA, no Ansible, no network access.
#
#   10-build-autoinstall.sh -c jump1.local.conf [-o out/jump1] [--no-iso]
#
# Output in the output directory:
#   user-data, meta-data       NoCloud seed (autoinstall under the 'autoinstall:' key, #cloud-config)
#   seed.iso                   the same two files on a volume labelled CIDATA (attach as 2nd CD-ROM)
#   SHA256SUMS                 checksums of the above
# user-data contains password hashes: treat the output like the sealed break-glass material.
#
# What gets installed and why: docs/jumphost-airgap-en.md, section "Unattended installation".

set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CONF=""; OUT=""; MAKE_ISO=1

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die()   { echo "ERROR: $*" >&2; exit 1; }

while (( $# )); do
    case $1 in
        -c|--config) CONF=${2:?}; shift ;;
        -o|--out)    OUT=${2:?}; shift ;;
        --no-iso)    MAKE_ISO=0 ;;
        -h|--help)   usage 0 ;;
        *)           usage 1 ;;
    esac
    shift
done
[[ -n $CONF && -r $CONF ]] || die "config file missing or unreadable (-c)"

# --- Load and check the configuration -----------------------------------------------------------
HOSTNAME="" DOMAIN="" IP_CIDR="" GATEWAY="" DNS_SERVERS="" NTP_SERVERS="" ADMIN_NETS=""
DISK=/dev/sda KEYBOARD=us TIMEZONE=Etc/UTC MIRROR_URL="" MIRROR_IP="" LOG_SERVER="" MONITORING_IP=""
BREAKGLASS_HASH="" KEYS_DIR=keys
TARGETS=() USERS=()
# shellcheck source=/dev/null
source "$CONF"
CONF_DIR=$(cd "$(dirname "$CONF")" && pwd)
[[ $KEYS_DIR == /* ]] || KEYS_DIR="$CONF_DIR/$KEYS_DIR"
OUT=${OUT:-$CONF_DIR/out/$HOSTNAME}

ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
cidr='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
hash_re='^\$(6|y)\$[^:[:space:]]+$'

[[ $HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "HOSTNAME '$HOSTNAME' is not a valid short host name"
[[ -n $DOMAIN ]]                     || die "DOMAIN is empty"
[[ $IP_CIDR =~ $cidr ]]              || die "IP_CIDR '$IP_CIDR' is not a.b.c.d/nn"
[[ $GATEWAY =~ $ipv4 ]]              || die "GATEWAY '$GATEWAY' is not an IPv4 address"
[[ $DISK == /dev/* ]]                || die "DISK '$DISK' must be a /dev path"
[[ $MIRROR_URL =~ ^https?:// ]]      || die "MIRROR_URL must be an http(s) URL of the internal mirror"
[[ $MIRROR_IP =~ $ipv4 ]]            || die "MIRROR_IP '$MIRROR_IP' is not an IPv4 address"
[[ $BREAKGLASS_HASH =~ $hash_re ]]   || die "BREAKGLASS_HASH must be a SHA-512 (\$6\$) or yescrypt (\$y\$) hash, not '$BREAKGLASS_HASH'"
[[ -n $ADMIN_NETS ]]                 || die "ADMIN_NETS is empty: nobody could connect"
(( ${#TARGETS[@]} ))                 || die "TARGETS is empty: the jump host would have nothing to relay to"
(( ${#USERS[@]} ))                   || die "USERS is empty"
for ip in $NTP_SERVERS $DNS_SERVERS $LOG_SERVER $MONITORING_IP; do
    [[ $ip =~ $ipv4 ]] || die "'$ip' (NTP_SERVERS/DNS_SERVERS/LOG_SERVER/MONITORING_IP) is not an IPv4 address"
done
[[ -n $NTP_SERVERS ]] || die "NTP_SERVERS is empty: audit logs need correct time"
IFS=',' read -ra admin_nets <<< "$ADMIN_NETS"
for n in "${admin_nets[@]}"; do
    n=${n// /}; [[ $n =~ $cidr || $n =~ $ipv4 ]] || die "ADMIN_NETS entry '$n' is not an IPv4 network"
done
SELF_IP=${IP_CIDR%/*}
FQDN=$HOSTNAME.$DOMAIN
mirror_port=80; [[ $MIRROR_URL == https://* ]] && mirror_port=443

# --- Stage the payload ----------------------------------------------------------------------------
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
cp -a "$HERE/rootfs/." "$STAGE/"
INSTALL_DIR=$STAGE/root/jumphost-install
mkdir -p "$INSTALL_DIR/keys" "$STAGE/etc/chrony/sources.d"
install -m 0755 "$HERE/setup-in-target.sh" "$INSTALL_DIR/setup-in-target.sh"

# Targets -> /etc/hosts, PermitOpen, nftables
permit_open=() nft_targets="" hosts=""
for t in "${TARGETS[@]}"; do
    read -r name ip ports extra <<< "$t"
    [[ -z ${extra:-} && -n ${ports:-} ]]       || die "TARGETS entry '$t' must be: name ip port[,port]"
    [[ $name =~ ^[a-z0-9.-]+$ && $name == *.* && ! $name =~ $ipv4 ]] || die "target name '$name' must be a fully qualified host name, not an IP (PermitOpen and WebAuthn need the name)"
    [[ $ip =~ $ipv4 ]]                          || die "target '$name': '$ip' is not an IPv4 address"
    [[ $ports =~ ^[0-9]+(,[0-9]+)*$ ]]          || die "target '$name': ports '$ports' must be like 8006,22"
    IFS=',' read -ra plist <<< "$ports"
    for p in "${plist[@]}"; do permit_open+=("$name:$p"); done
    nft_targets+="        ip daddr $ip tcp dport { ${ports//,/, } } ct state new log prefix \"jump-fwd: \" flags skuid accept"$'\n'
    hosts+="$ip $name ${name%%.*}"$'\n'
done

nft_base=""
for ip in $NTP_SERVERS; do nft_base+="        ip daddr $ip udp dport 123 accept"$'\n'; done
for ip in $DNS_SERVERS; do nft_base+="        ip daddr $ip meta l4proto { tcp, udp } th dport 53 accept"$'\n'; done
nft_base+="        ip daddr $MIRROR_IP tcp dport $mirror_port accept"$'\n'
[[ -n $LOG_SERVER ]] && nft_base+="        ip daddr $LOG_SERVER tcp dport 514 accept"$'\n'
nft_in=""
[[ -n $MONITORING_IP ]] && nft_in="        ip saddr $MONITORING_IP ip daddr \$SELF tcp dport 6556 accept"$'\n'

admin_set=$(IFS=','; echo "${admin_nets[*]}" | sed 's/ //g; s/,/, /g')

# Replace one placeholder line (@NAME@ alone on a line) by a multi-line block
replace_block() {   # file placeholder block
    local f=$1 ph=$2 block=$3 tmp
    tmp=$(mktemp)
    awk -v ph="$ph" -v block="${block%$'\n'}" '$0 == ph { if (block != "") print block; next } { print }' "$f" > "$tmp"
    cat "$tmp" > "$f"; rm -f "$tmp"
}
nft=$STAGE/etc/nftables.conf
replace_block "$nft" "@NFT_OUT_BASE@" "$nft_base"
replace_block "$nft" "@NFT_OUT_TARGETS@" "$nft_targets"
replace_block "$nft" "@NFT_IN_EXTRA@" "$nft_in"

# Simple placeholders in all staged text files
while IFS= read -r -d '' f; do
    sed -i -e "s|@SELF_IP@|$SELF_IP|g" -e "s|@ADMIN_NETS@|$admin_set|g" \
           -e "s|@PERMIT_OPEN@|${permit_open[*]}|g" -e "s|@HOSTNAME@|$HOSTNAME|g" -e "s|@FQDN@|$FQDN|g" "$f"
done < <(find "$STAGE/etc" "$STAGE/usr" -type f -print0)

# Time, logging
: > "$STAGE/etc/chrony/sources.d/internal.sources"
for ip in $NTP_SERVERS; do echo "server $ip iburst" >> "$STAGE/etc/chrony/sources.d/internal.sources"; done
if [[ -n $LOG_SERVER ]]; then
    mkdir -p "$STAGE/etc/rsyslog.d"
    echo "*.* @@$LOG_SERVER:514" > "$STAGE/etc/rsyslog.d/90-remote.conf"
fi
printf '%s' "$hosts" > "$INSTALL_DIR/hosts"

# Accounts and keys
: > "$INSTALL_DIR/users"
for u in "${USERS[@]}"; do
    IFS=':' read -r name group hash extra <<< "$u"
    [[ -z ${extra:-} ]]                                  || die "USERS entry for '$name' has too many fields"
    [[ $name =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]              || die "user name '$name' is not valid"
    [[ $name != breakglass && $name != root ]]           || die "'$name' is reserved"
    case $group in
        jump-admins) [[ $hash =~ $hash_re ]] || die "jump-admin '$name' needs a password hash for sudo" ;;
        jump-users)  [[ $hash == '*' || $hash =~ $hash_re ]] || die "jump-user '$name': hash must be '*' or a hash" ;;
        *)           die "user '$name': group must be jump-admins or jump-users" ;;
    esac
    keyfile=$KEYS_DIR/$name.pub
    [[ -r $keyfile ]] || die "no key file $keyfile for user '$name'"
    if grep -vE '^[[:space:]]*(#|$)' "$keyfile" | grep -vqE '^(sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) '; then
        die "$keyfile contains a key that is not a FIDO2 (sk-) key"
    fi
    grep -qE '^sk-' "$keyfile" || die "$keyfile contains no key"
    install -m 0644 "$keyfile" "$INSTALL_DIR/keys/$name"
    echo "$name:$group:$hash" >> "$INSTALL_DIR/users"
done

find "$STAGE" -type d -exec chmod 0755 {} +
chmod 0700 "$INSTALL_DIR"
payload=$(tar -C "$STAGE" --owner=0 --group=0 --numeric-owner -czf - . | base64 -w0)

# --- user-data --------------------------------------------------------------------------------------
nameservers=""
if [[ -n $DNS_SERVERS ]]; then
    nameservers="        nameservers:
          addresses: [${DNS_SERVERS// /, }]
          search: [$DOMAIN]"
fi
mkdir -p "$OUT"
umask 077
{
cat <<EOF
#cloud-config
# Jump host $FQDN, generated by jumphost/10-build-autoinstall.sh from $(basename "$CONF") on $(date -u +%F).
# Contains password hashes: handle like sealed break-glass material, delete after the installation.
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard: {layout: $KEYBOARD}
  timezone: $TIMEZONE
  source: {id: ubuntu-server-minimal}
  identity:
    hostname: $HOSTNAME
    realname: Break-glass (console only)
    username: breakglass
    password: '$BREAKGLASS_HASH'
  ssh:
    install-server: true
    allow-pw: false
  apt:
    preserve_sources_list: false
    geoip: false
    fallback: abort
    mirror-selection:
      primary:
        - uri: $MIRROR_URL
          arches: [amd64]
    security:
      - uri: $MIRROR_URL
        arches: [default]
  network:
    version: 2
    ethernets:
      nic0:
        match: {name: "en*"}
        addresses: [$IP_CIDR]
        routes: [{to: default, via: $GATEWAY}]
EOF
[[ -n $nameservers ]] && echo "$nameservers"
cat <<EOF
  storage:
    swap: {size: 0}
    config:
      - {type: disk, id: d1, path: $DISK, ptable: gpt, wipe: superblock-recursive, preserve: false, grub_device: false}
      - {type: partition, id: p-efi, device: d1, size: 1G, flag: boot, grub_device: true}
      - {type: partition, id: p-boot, device: d1, size: 2G}
      - {type: partition, id: p-pv, device: d1, size: -1}
      - {type: lvm_volgroup, id: vg-sys, name: vg_sys, devices: [p-pv]}
      - {type: lvm_partition, id: lv-root, volgroup: vg-sys, name: root, size: 12G}
      - {type: lvm_partition, id: lv-home, volgroup: vg-sys, name: home, size: 2G}
      - {type: lvm_partition, id: lv-tmp, volgroup: vg-sys, name: tmp, size: 2G}
      - {type: lvm_partition, id: lv-var, volgroup: vg-sys, name: var, size: 6G}
      - {type: lvm_partition, id: lv-vartmp, volgroup: vg-sys, name: vartmp, size: 2G}
      - {type: lvm_partition, id: lv-log, volgroup: vg-sys, name: log, size: 6G}
      - {type: lvm_partition, id: lv-audit, volgroup: vg-sys, name: audit, size: 5G}
      - {type: lvm_partition, id: lv-swap, volgroup: vg-sys, name: swap, size: 2G}
      - {type: format, id: f-efi, volume: p-efi, fstype: fat32}
      - {type: format, id: f-boot, volume: p-boot, fstype: ext4}
      - {type: format, id: f-root, volume: lv-root, fstype: ext4}
      - {type: format, id: f-home, volume: lv-home, fstype: ext4}
      - {type: format, id: f-tmp, volume: lv-tmp, fstype: ext4}
      - {type: format, id: f-var, volume: lv-var, fstype: ext4}
      - {type: format, id: f-vartmp, volume: lv-vartmp, fstype: ext4}
      - {type: format, id: f-log, volume: lv-log, fstype: ext4}
      - {type: format, id: f-audit, volume: lv-audit, fstype: ext4}
      - {type: format, id: f-swap, volume: lv-swap, fstype: swap}
      - {type: mount, id: m-root, device: f-root, path: /}
      - {type: mount, id: m-boot, device: f-boot, path: /boot, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-efi, device: f-efi, path: /boot/efi, options: "umask=0077"}
      - {type: mount, id: m-home, device: f-home, path: /home, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-tmp, device: f-tmp, path: /tmp, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-var, device: f-var, path: /var, options: "nodev,nosuid"}
      - {type: mount, id: m-vartmp, device: f-vartmp, path: /var/tmp, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-log, device: f-log, path: /var/log, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-audit, device: f-audit, path: /var/log/audit, options: "nodev,nosuid,noexec"}
      - {type: mount, id: m-swap, device: f-swap, path: ""}
  packages:
    - openssh-server
    - nftables
    - auditd
    - aide
    - apparmor-utils
    - chrony
    - rsyslog
    - libpam-pwquality
    - unattended-upgrades
    - qemu-guest-agent
  updates: security
  shutdown: poweroff
  late-commands:
    - echo '$payload' | base64 -d | tar -xzf - -C /target --no-overwrite-dir
    - curtin in-target --target=/target -- /bin/bash /root/jumphost-install/setup-in-target.sh
EOF
} > "$OUT/user-data"
printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$HOSTNAME" "$(date -u +%Y%m%d%H%M%S)" "$HOSTNAME" > "$OUT/meta-data"

# --- Seed ISO (NoCloud, volume label CIDATA) ------------------------------------------------------------
files=(user-data meta-data)
if (( MAKE_ISO )); then
    rm -f "$OUT/seed.iso"
    if command -v cloud-localds >/dev/null; then
        cloud-localds "$OUT/seed.iso" "$OUT/user-data" "$OUT/meta-data"
    elif command -v xorriso >/dev/null; then
        xorriso -as mkisofs -quiet -output "$OUT/seed.iso" -volid CIDATA -joliet -rock "$OUT/user-data" "$OUT/meta-data"
    elif command -v genisoimage >/dev/null; then
        genisoimage -quiet -output "$OUT/seed.iso" -volid CIDATA -joliet -rock "$OUT/user-data" "$OUT/meta-data"
    else
        die "no ISO tool found (cloud-localds, xorriso or genisoimage); install one or use --no-iso"
    fi
    files+=(seed.iso)
fi
(cd "$OUT" && sha256sum "${files[@]}" > SHA256SUMS)

echo "Built autoinstall for $FQDN in $OUT:"
(cd "$OUT" && cat SHA256SUMS)
echo "Targets: ${permit_open[*]}"
echo "Next: upload seed.iso to Proxmox, attach it as second CD-ROM next to the Ubuntu ISO, boot (guide, section 'Unattended installation')."
