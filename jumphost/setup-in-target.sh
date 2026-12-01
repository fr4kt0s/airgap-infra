#!/usr/bin/env bash
# Runs inside the installed system at the end of the autoinstall (late-commands, via curtin in-target).
# Input: the payload unpacked to / (configuration files) and to /root/jumphost-install/ (users, keys, hosts).
# Kept small on purpose: everything it configures is a file in jumphost/rootfs/ or generated from the config.
set -euo pipefail
IN=/root/jumphost-install

# --- Remove what a jump host does not need (Ubuntu guide step 4.2, jump host guide step 3.2) --------
remove=(snapd ufw cloud-init apport popularity-contest landscape-common modemmanager
        multipath-tools lxd-installer ubuntu-pro-client motd-news-config
        gcc g++ make build-essential python3-pip git curl wget
        netcat-openbsd netcat-traditional nmap socat telnet ftp tcpdump)
installed=()
for p in "${remove[@]}"; do
    if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed'; then
        installed+=("$p")
    fi
done
if (( ${#installed[@]} )); then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y "${installed[@]}"
fi
DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y
apt-mark hold snapd >/dev/null 2>&1 || true
rm -rf /snap /var/snap /var/lib/snapd

# --- Groups, accounts, keys ---------------------------------------------------------------------
getent group jump-admins >/dev/null || groupadd jump-admins
getent group jump-users  >/dev/null || groupadd jump-users
# users: name:group:password-hash ('*' = no password, tunnel only)
while IFS=: read -r name group hash; do
    [[ -z $name || $name == \#* ]] && continue
    if [[ $group == jump-admins ]]; then shell=/bin/bash; else shell=/usr/sbin/nologin; fi
    if ! id "$name" >/dev/null 2>&1; then
        useradd --create-home --shell "$shell" --groups "$group" "$name"
    fi
    usermod --password "$hash" "$name"
done < "$IN/users"
install -d -m 0755 -o root -g root /etc/ssh/authorized_keys
for f in "$IN"/keys/*; do
    [[ -e $f ]] || continue
    install -m 0644 -o root -g root "$f" "/etc/ssh/authorized_keys/$(basename "$f")"
done
# The break-glass account (created by the installer's identity section) logs in at the console only:
# it is in no group listed in AllowGroups, and it has no key.
usermod --shell /bin/bash breakglass

# --- Name resolution for the targets without DNS --------------------------------------------------
if ! grep -q '^# jumphost targets' /etc/hosts; then
    { echo "# jumphost targets (generated, see jumphost/README.md)"; cat "$IN/hosts"; } >> /etc/hosts
fi

# --- Permissions of the installed files -------------------------------------------------------------
chmod 0440 /etc/sudoers.d/60-jumphost
visudo -cf /etc/sudoers.d/60-jumphost
chmod 0600 /etc/ssh/sshd_config.d/00-jumphost.conf
chmod 0640 /etc/audit/rules.d/50-jumphost.rules
chmod 0700 /etc/nftables.conf
chmod 0755 /usr/local/sbin/jumphost-firstboot
sshd -t

# --- Small CIS items (Ubuntu guide step 4.15) ---------------------------------------------------
echo root > /etc/cron.allow; echo root > /etc/at.allow
rm -f /etc/cron.deny /etc/at.deny
chmod 0600 /etc/cron.allow /etc/at.allow
sed -ri 's/^#?UMASK\s+.*/UMASK 027/' /etc/login.defs
systemctl disable motd-news.timer >/dev/null 2>&1 || true

# --- Services -----------------------------------------------------------------------------------
systemctl mask ssh.socket
systemctl enable ssh.service nftables.service auditd.service chrony.service \
    rsyslog.service unattended-upgrades.service apparmor.service jumphost-firstboot.service
systemctl enable qemu-guest-agent.service 2>/dev/null || true   # static unit on some releases
# Login prompt on the VM serial console (Proxmox: serial0: socket, opened with qm terminal on the node)
# for the break-glass account when the web UI is unreachable (guide, step 12).
systemctl enable serial-getty@ttyS0.service

rm -rf "$IN"
echo "jumphost setup done"
