#!/usr/bin/env bash
# Offline tests for jumphost/10-build-autoinstall.sh: builds the example configuration, then checks
#  - user-data is valid YAML and (if AUTOINSTALL_SCHEMA points to subiquity's autoinstall-schema.json)
#    valid against the autoinstall schema
#  - the payload unpacks, has no unreplaced placeholders and contains the expected files
#  - nftables accepts the rule set (nft -c, if nft and the privileges are available)
#  - sshd accepts the configuration (sshd -t, if sshd is installed)
#  - wrong input is rejected (plain SSH key, missing hash, bad target, no targets)
# Needs: bash, python3 with PyYAML (jsonschema optional), openssl.
set -Eeuo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUILD=$HERE/../10-build-autoinstall.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { echo "ok    $*"; pass=$((pass + 1)); }
bad() { echo "FAIL  $*"; fail=$((fail + 1)); }
skip(){ echo "skip  $*"; }

hash=$(openssl passwd -6 -salt testsalt 'Test-Passw0rd-for-CI-only!')
# Syntactically valid FIDO2 public keys (random blobs, never usable for login)
fake_sk() { echo "$1 $(head -c 64 /dev/urandom | base64 -w0) $2"; }

mk_conf() {   # dir
    mkdir -p "$1/keys"
    sed -e "s|^BREAKGLASS_HASH=.*|BREAKGLASS_HASH='$hash'|" \
        -e "s|'admin1:jump-admins:CHANGE-ME'|'admin1:jump-admins:$hash'|" \
        "$HERE/../jumphost.conf.example" > "$1/test.local.conf"
    fake_sk sk-ssh-ed25519@openssh.com admin1-key1 >  "$1/keys/admin1.pub"
    fake_sk sk-ecdsa-sha2-nistp256@openssh.com admin1-key2 >> "$1/keys/admin1.pub"
    fake_sk sk-ssh-ed25519@openssh.com user1 > "$1/keys/user1.pub"
}

# --- 1. Build the example --------------------------------------------------------------------------
mk_conf "$T/good"
if "$BUILD" -c "$T/good/test.local.conf" -o "$T/good/out" --no-iso > "$T/build.log" 2>&1; then
    ok "build of the example configuration"
else
    bad "build of the example configuration"; cat "$T/build.log"; exit 1
fi
UD=$T/good/out/user-data
grep -q '^#cloud-config' "$UD" && ok "user-data starts with #cloud-config" || bad "user-data header"
[[ -s $T/good/out/meta-data ]] && ok "meta-data written" || bad "meta-data missing"
(cd "$T/good/out" && sha256sum -c --quiet SHA256SUMS) && ok "SHA256SUMS match" || bad "SHA256SUMS"
[[ $(stat -c %a "$UD") == 600 ]] && ok "user-data mode 0600" || bad "user-data mode is $(stat -c %a "$UD")"

# --- 2. YAML and autoinstall schema -------------------------------------------------------------------
python3 - "$UD" "${AUTOINSTALL_SCHEMA:-}" > "$T/py.log" 2>&1 <<'EOF' && ok "YAML parses${AUTOINSTALL_SCHEMA:+, valid against the autoinstall schema}" || { bad "YAML/schema"; cat "$T/py.log"; }
import json, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
ai = doc["autoinstall"]
assert ai["version"] == 1
assert ai["identity"]["username"] == "breakglass"
assert ai["ssh"]["allow-pw"] is False
assert ai["apt"]["fallback"] == "abort"
assert len(ai["late-commands"]) == 2
if sys.argv[2]:
    import jsonschema
    jsonschema.validate(ai, json.load(open(sys.argv[2])))
EOF

# --- 3. Payload -----------------------------------------------------------------------------------
mkdir -p "$T/target"
python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["autoinstall"]["late-commands"][0])' "$UD" \
    | sed -E "s/^echo '([^']+)'.*/\1/" | base64 -d | tar -xzf - -C "$T/target"
for f in etc/ssh/sshd_config.d/00-jumphost.conf etc/nftables.conf etc/audit/rules.d/50-jumphost.rules \
         etc/sudoers.d/60-jumphost etc/chrony/sources.d/internal.sources etc/rsyslog.d/90-remote.conf \
         root/jumphost-install/setup-in-target.sh root/jumphost-install/users root/jumphost-install/hosts \
         root/jumphost-install/keys/admin1 root/jumphost-install/keys/user1 usr/local/sbin/jumphost-firstboot; do
    [[ -f $T/target/$f ]] || bad "payload lacks $f"
done
ok "payload contains the expected files"
if grep -rlE '@[A-Z_]+@' "$T/target" >/dev/null; then bad "unreplaced placeholders: $(grep -rlE '@[A-Z_]+@' "$T/target")"; else ok "no unreplaced placeholders"; fi
grep -q '^PermitOpen pve1.intern.example.de:8006 pve1.intern.example.de:22 .*pbs1.intern.example.de:8007 pbs1.intern.example.de:22$' \
    "$T/target/etc/ssh/sshd_config.d/00-jumphost.conf" && ok "PermitOpen lists every target" || bad "PermitOpen"
grep -q 'ip daddr 10.10.0.21 tcp dport { 8007, 22 } ct state new log prefix "jump-fwd: " flags skuid accept' \
    "$T/target/etc/nftables.conf" && ok "nftables target rule with skuid logging" || bad "nftables target rule"
grep -q '^10.10.0.11 pve1.intern.example.de pve1$' "$T/target/root/jumphost-install/hosts" && ok "hosts entries" || bad "hosts entries"
grep -qx "user1:jump-users:\*" "$T/target/root/jumphost-install/users" && ok "tunnel-only user without password" || bad "users file"
bash -n "$T/target/root/jumphost-install/setup-in-target.sh" && ok "setup script syntax" || bad "setup script syntax"

# --- 4. nftables and sshd syntax --------------------------------------------------------------------
if command -v nft >/dev/null && nft -c -f "$T/target/etc/nftables.conf" 2> "$T/nft.log"; then
    ok "nft -c accepts the rule set"
elif command -v nft >/dev/null && ! grep -qi 'operation not permitted' "$T/nft.log"; then
    bad "nft -c"; cat "$T/nft.log"
else
    skip "nft -c (nft missing or no privileges)"
fi
SSHD=$(command -v sshd || echo /usr/sbin/sshd)
if [[ -x $SSHD ]]; then
    ssh-keygen -q -t ed25519 -N '' -f "$T/hostkey"
    # The ListenAddress of the example is not local; sshd -t does not bind, so that is fine.
    printf 'HostKey %s\nUsePAM yes\nInclude %s\n' "$T/hostkey" "$T/target/etc/ssh/sshd_config.d/00-jumphost.conf" > "$T/sshd_config"
    if "$SSHD" -t -f "$T/sshd_config" 2> "$T/sshd.log"; then
        ok "sshd -t accepts the configuration ($("$SSHD" -V 2>&1 | cut -d, -f1))"
    elif grep -q 'Missing privilege separation directory' "$T/sshd.log"; then
        skip "sshd -t (create /run/sshd to run it)"
    else
        bad "sshd -t"; cat "$T/sshd.log"
    fi
else
    skip "sshd -t (sshd not installed)"
fi

# --- 5. Wrong input is rejected ------------------------------------------------------------------------
expect_fail() {   # description sed-expression-or-command
    local name=$1; shift
    rm -rf "$T/neg"; mk_conf "$T/neg"; "$@"
    if "$BUILD" -c "$T/neg/test.local.conf" -o "$T/neg/out" --no-iso > "$T/neg.log" 2>&1; then
        bad "accepted: $name"
    else
        ok "rejected: $name ($(grep -m1 ERROR "$T/neg.log" | cut -c1-70))"
    fi
}
expect_fail "plain ed25519 key" eval 'echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample user1" > "$T/neg/keys/user1.pub"'
expect_fail "break-glass hash CHANGE-ME" sed -i "s|^BREAKGLASS_HASH=.*|BREAKGLASS_HASH='CHANGE-ME'|" "$T/neg/test.local.conf"
expect_fail "admin without sudo hash" sed -i "s|'admin1:jump-admins:[^']*'|'admin1:jump-admins:*'|" "$T/neg/test.local.conf"
expect_fail "target given as IP only" sed -i 's|"pve1.intern.example.de 10.10.0.11 8006,22"|"10.10.0.11 10.10.0.11 8006"|' "$T/neg/test.local.conf"
expect_fail "missing key file" rm -f "$T/neg/keys/user1.pub"
expect_fail "no targets" eval 'echo "TARGETS=()" >> "$T/neg/test.local.conf"'

echo "passed: $pass, failed: $fail"
(( fail == 0 ))
