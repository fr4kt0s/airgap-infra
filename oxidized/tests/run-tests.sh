#!/usr/bin/env bash
# Offline tests for check-configs.py, 20-check-backups.sh and the Checkmk local check.
# Uses mock configurations, a local bare git repository and a local HTTP server instead of
# Oxidized. Run from anywhere: oxidized/tests/run-tests.sh   Needs: bash, git, python3-yaml.

set -Eeuo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
pid=""
cleanup() { [[ -n $pid ]] && kill "$pid" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

pass=0
ok()   { pass=$((pass + 1)); echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; exit 1; }
expect_rc() { local want=$1; shift; local rc=0; "$@" >"$T/out" 2>&1 || rc=$?
              [[ $rc == "$want" ]] || { cat "$T/out" >&2; fail "rc $rc != $want: $*"; }; }

# --- fixtures ------------------------------------------------------------------------------
mkdir -p "$T/cfg/core" "$T/cfg/firewall"
cat >"$T/cfg/core/sw-core1" <<'EOF'
service password-encryption
hostname sw-core1
aaa new-model
enable secret 9 $9$abc
username oxidized privilege 15 secret 9 $9$xyz
no ip http server
ntp server 10.20.0.11
logging host 10.20.0.31
banner login ^C Authorised access only ^C
line vty 0 4
 access-class MGMT in
 exec-timeout 10 0
 transport input ssh
end
EOF
sed -e 's/sw-core1/sw-core2/' -e 's/^ transport input ssh/ transport input telnet ssh/' \
    -e '/^enable secret/a snmp-server community TOPSECRET RO' \
    "$T/cfg/core/sw-core1" >"$T/cfg/core/sw-core2"
cat >"$T/cfg/firewall/fw1" <<'EOF'
<opnsense><system>
  <webgui>
    <protocol>https</protocol>
  </webgui>
  <ssh><passwordauth>1</passwordauth></ssh>
  <timeservers>10.20.0.11</timeservers>
</system></opnsense>
EOF
cp "$here/router.db.example" "$T/router.db"     # sw-acc1 has no configuration on purpose
python3 - "$here/rules/baseline.yaml" "$T/rules.yaml" <<'EOF'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for r in d["rules"]:
    if r["id"] == "opn-ssh-no-password":
        r["except"] = [{"node": "fw1", "reason": "test", "ticket": "NET-12", "review_by": "2026-12-31"}]
    if r["id"] == "ios-no-telnet":
        r["except"] = [{"node": "sw-core2", "reason": "test", "ticket": "NET-1", "review_by": "2026-01-01"}]
yaml.safe_dump(d, open(sys.argv[2], "w"))
EOF

# --- check-configs.py ----------------------------------------------------------------------
CC=(python3 "$here/check-configs.py" --rules "$T/rules.yaml" --router-db "$T/router.db")
expect_rc 2 "${CC[@]}" --configs "$T/cfg" --checkmk "$T/state/checkmk.txt" --today 2026-11-30
grep -q 'CRIT sw-core2 ios-no-telnet' "$T/out"          || fail "expired exception not reported"
grep -q 'CRIT sw-core2 ios-no-snmp-community' "$T/out"  || fail "community not found"
grep -q 'OK   fw1 opn-ssh-no-password' "$T/out"         || fail "valid exception not accepted"
grep -q 'WARN sw-acc1: no backed-up' "$T/out"           || fail "missing backup not reported"
grep -q 'sw-core1' "$T/out"                             && fail "clean node reported"
grep -q '^2 "Network config compliance" crit=2|warn=0|accepted=1|missing=1 ' "$T/state/checkmk.txt" \
    || fail "checkmk line wrong"
grep -rq TOPSECRET "$T/out" "$T/state" && fail "configuration text leaked into output"
ok "check-configs: findings, exceptions, missing nodes, no secrets in output"

expect_rc 2 "${CC[@]}" --configs "$T/cfg" --today 2027-01-15
grep -q 'CRIT fw1 opn-ssh-no-password' "$T/out" || fail "exception not expired after review_by"
ok "check-configs: exceptions expire"

expect_rc 3 "${CC[@]}" --configs "$T/nonexistent"
printf 'rules:\n  - id: x\n    title: t\n    models: [ios]\n    severity: high\n    reason: r\n    must_match: a\n' >"$T/bad.yaml"
expect_rc 3 python3 "$here/check-configs.py" --rules "$T/bad.yaml" --router-db "$T/router.db" --configs "$T/cfg"
ok "check-configs: input errors exit 3"

# --- 20-check-backups.sh against a bare repository -----------------------------------------
git init -q --bare "$T/repo.git"
git init -q "$T/wc"
cp -r "$T/cfg/." "$T/wc/"
git -C "$T/wc" add -A
git -C "$T/wc" -c user.name=test -c user.email=test@example.invalid commit -qm init
git -C "$T/wc" push -q "$T/repo.git" HEAD:refs/heads/master 2>/dev/null
git --git-dir="$T/repo.git" symbolic-ref HEAD refs/heads/master
ENVS=(OX_ROUTERDB="$T/router.db" RULES="$T/rules.yaml" CHECKER="$here/check-configs.py" STATE_DIR="$T/s2")
expect_rc 2 env "${ENVS[@]}" OX_REPO="$T/repo.git" "$here/20-check-backups.sh" --quiet
grep -q '^2 "Network config compliance" crit=2' "$T/s2/checkmk.txt" || fail "wrapper status wrong"
expect_rc 3 env "${ENVS[@]}" OX_REPO="$T/missing.git" "$here/20-check-backups.sh"
grep -q 'check failed: repository not found' "$T/s2/checkmk.txt" || fail "error not in status file"
git init -q --bare "$T/empty.git"
expect_rc 3 env "${ENVS[@]}" OX_REPO="$T/empty.git" "$here/20-check-backups.sh"
ok "20-check-backups: exports HEAD, reports errors to Checkmk"

# --- Checkmk local check ---------------------------------------------------------------------
mkdir -p "$T/api"
# Recent timestamps relative to now, so the test does not expire (fw1 stays stale on purpose).
recent=$(date -u -d '-1 hour' '+%Y-%m-%d %H:%M:%S UTC')
cat >"$T/api/nodes.json" <<EOF
[{"name":"sw-core1","last":{"end":"$recent","status":"success"}},
 {"name":"sw-core2","last":{"end":"$recent","status":"no_connection"}},
 {"name":"sw-acc1","last":null},
 {"name":"fw1","last":{"end":"2020-01-01 00:00:00 +0000","status":"success"}}]
EOF
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
(cd "$T/api" && exec python3 -m http.server "$port" --bind 127.0.0.1 >/dev/null 2>&1) & pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:$port/nodes.json')" 2>/dev/null && break
    sleep 0.3
done
OX_API="http://127.0.0.1:$port/nodes.json" OX_CHECK_FILE="$T/s2/checkmk.txt" \
    python3 "$here/checkmk/oxidized_status" >"$T/out"
grep -q '^2 "Oxidized backups" nodes=4|failed=1|never=1|stale=1 ' "$T/out" || { cat "$T/out"; fail "backup status wrong"; }
grep -q '^0 "Network config check" ' "$T/out" || fail "check age wrong"
kill "$pid"; pid=""
OX_API="http://127.0.0.1:1/nodes.json" OX_CHECK_FILE="$T/none" python3 "$here/checkmk/oxidized_status" >"$T/out"
grep -q '^2 "Oxidized backups" - API' "$T/out" && grep -q '^1 "Network config check" - no result' "$T/out" \
    || fail "unreachable API / missing file not reported"
ok "oxidized_status: backup states and API errors"

echo "all $pass tests passed"
