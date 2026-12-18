#!/usr/bin/env bash
# Runs inside the throwaway container as root (see run.sh). Never run this on a real server:
# it overwrites .env and the FreeRADIUS config, and adds a RADIUS user with a published password.
set -euo pipefail

if [[ ! -f /etc/genie-e2e-container ]] || ! systemd-detect-virt --container --quiet; then
    echo "Refusing to run: this is not the e2e test container. To run the tests, use tests/e2e/run.sh on a machine with Docker." >&2
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
export DEBIAN_FRONTEND=noninteractive

mysql_password='E2e-root-pass-1'
radius_user='e2e-user'
radius_pass='e2e-pass'
ip="$(hostname -I | awk '{print $1}')"
out="$(mktemp)"

log()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nFAIL: %s\n' "$*" >&2; exit 1; }

diagnostics() {
    local status=$?
    [[ $status -eq 0 ]] && return
    log "Diagnostics"
    cat /tmp/_genie_output 2>/dev/null || true
    journalctl -u freeradius --no-pager -n 60 || true
    tail -n 60 /var/log/freeradius/radius.log 2>/dev/null || true
    freeradius -XC 2>&1 | tail -n 40 || true
}
trap diagnostics EXIT

genie() {
    expect tests/e2e/drive.exp "$@" | tee "$out"
    if grep -Eiq 'FAILED|Failed to|Whoops|Fatal error|Uncaught|Can.t find the MySQL|Composer detected issues' "$out"; then
        fail "genie reported an error (see output above)"
    fi
    if grep -Eq '(Warning|Deprecated|Notice):' "$out"; then
        echo "::warning::genie printed PHP warnings or deprecations on $(. /etc/os-release; echo "$VERSION_ID")"
    fi
}

db()     { mysql -uroot -p"$mysql_password" -N -B "$@"; }
radtest_reply() { radtest "$1" "$2" "$ip" 0 "$3" 2>&1 || true; }

expect_freeradius_healthy() {
    systemctl is-active --quiet freeradius || fail "freeradius is not running"
    freeradius -XC >/dev/null 2>&1 || fail "freeradius -XC rejects the configuration"
}

expect_mariadb_listening_on() {
    local want="$1" addrs
    addrs="$(ss -ltnH 'sport = :3306' | awk '{print $4}')"
    case "$want" in
        all)   grep -Eq '^(0\.0\.0\.0|\*|\[::\]):3306$' <<<"$addrs" || fail "MariaDB is not listening on all interfaces: $addrs" ;;
        local) [[ "$addrs" == "127.0.0.1:3306" ]] || fail "MariaDB is not listening only on 127.0.0.1: $addrs" ;;
    esac
}

log "Install packages (Knowledge Base: Getting Started)"
apt-get update
apt-get upgrade -y
apt-get install -y php-cli php-mbstring php-mysql unzip git
apt-get install -y mariadb-server mariadb-client
apt-get install -y freeradius freeradius-common freeradius-utils freeradius-mysql

log "Secure MariaDB (Knowledge Base: Securing MariaDB)"
MYSQL_PASSWORD="$mysql_password" expect -c '
    set timeout 60
    spawn /usr/bin/mysql_secure_installation
    expect {
        -re {Enter current password}            { send "\r";                    exp_continue }
        -re {unix_socket authentication}         { send "n\r";                   exp_continue }
        -re {(Change|Set) the root password}     { send "y\r";                   exp_continue }
        -re {Re-enter new password:}             { send "$env(MYSQL_PASSWORD)\r"; exp_continue }
        -re {New password:}                      { send "$env(MYSQL_PASSWORD)\r"; exp_continue }
        -re {Remove anonymous users}             { send "y\r";                   exp_continue }
        -re {Disallow root login remotely}       { send "y\r";                   exp_continue }
        -re {Remove test database}               { send "y\r";                   exp_continue }
        -re {Reload privilege tables}            { send "y\r";                   exp_continue }
        timeout { puts "\nE2E: mysql_secure_installation timed out"; exit 1 }
        eof
    }
    lassign [wait] pid spawnid oserr status
    exit $status
'
db -e 'SELECT 1' >/dev/null || fail "root cannot log in to MariaDB with the password"

log "Configure genie (Knowledge Base: Configuring Genie)"
cp .env.example .env
sed -i "s/^MYSQL_PASSWORD=changeme$/MYSQL_PASSWORD=${mysql_password}/" .env
grep -qx "MYSQL_PASSWORD=${mysql_password}" .env || fail ".env.example no longer has MYSQL_PASSWORD=changeme"

# Top menu: 0 Initial, 1 NAS, 2 MySQL remote access, 3 Third party, 4 Quit.
# Each submenu lists its actions, then "Go back one level" last.

log "Genie: initial configuration"
genie menu 0 menu 0 menu 1 menu 2 menu 4 eof -
[[ "$(grep -c 'SUCCESS!' "$out")" -eq 2 ]] || fail "initial configuration did not report SUCCESS twice"
mysql -uradius -p"$mysql_password" -N -B radius -e 'SELECT COUNT(*) FROM nas; SELECT COUNT(*) FROM radcheck; SELECT COUNT(*) FROM radacct' >/dev/null \
    || fail "the radius user cannot read the FreeRADIUS schema"
grep -q 'radpass' /etc/freeradius/3.0/mods-available/sql && fail "the SQL module still has the placeholder password"
[[ -L /etc/freeradius/3.0/mods-enabled/sql ]] || fail "the SQL module is not enabled"
expect_freeradius_healthy

log "Genie: add a NAS"
genie menu 1 menu 0 expect 'NAS IP address' type "$ip" expect 'short name' type 'e2e-nas!' menu 2 menu 3 menu 4 eof -
secret="$(grep -oE 'random secret of [a-z0-9]{16}' "$out" | awk '{print $4}')"
[[ -n "$secret" ]] || fail "genie did not print the NAS secret"
grep -q "$ip (e2enas)" "$out" || fail "List NAS entries does not show the new NAS"
[[ "$(db radius -e "SELECT secret FROM nas WHERE nasname='$ip'")" == "$secret" ]] || fail "the NAS row does not hold the printed secret"
expect_freeradius_healthy

log "RADIUS: authentication and accounting through SQL"
db radius -e "INSERT INTO radcheck (username, attribute, op, value) VALUES ('$radius_user', 'Cleartext-Password', ':=', '$radius_pass')"
radtest_reply "$radius_user" "$radius_pass" "$secret" | grep -q 'Access-Accept' || fail "the right password was not accepted"
radtest_reply "$radius_user" 'wrong-pass' "$secret" | grep -q 'Access-Reject' || fail "a wrong password was not rejected"
for status in Start Stop; do
    printf 'User-Name=%s,Acct-Status-Type=%s,Acct-Session-Id=e2e-1,NAS-IP-Address=%s,NAS-Port=0,Framed-IP-Address=10.99.0.2,Acct-Session-Time=5\n' \
        "$radius_user" "$status" "$ip" \
        | radclient -x "$ip:1813" acct "$secret" 2>&1 | grep -q 'Accounting-Response' || fail "accounting $status was not acknowledged"
done
[[ "$(db radius -e "SELECT COUNT(*) FROM radacct WHERE acctsessionid='e2e-1' AND acctstoptime IS NOT NULL")" == 1 ]] \
    || fail "accounting Start/Stop did not produce one closed radacct row"

log "Genie: enable remote access and add remote users"
genie menu 2 menu 0 \
      menu 2 expect 'IP address of the remote server' type "$ip" \
      menu 2 expect 'IP address of the remote server' type d \
      menu 3 menu 5 menu 4 eof -
mapfile -t users < <(grep -oE 'username [a-z0-9]{16} and the password [a-z0-9]{16}' "$out" | awk '{print $2" "$6}')
[[ "${#users[@]}" -eq 2 ]] || fail "expected two remote users to be created, got ${#users[@]}"
read -r ip_user ip_pass <<<"${users[0]}"
read -r default_user _ <<<"${users[1]}"
grep -q "$ip_user can be used from $ip" "$out" || fail "List remote access users does not show the IP user"
grep -Eq '^#bind-address' /etc/mysql/mariadb.conf.d/50-server.cnf || fail "bind-address was not commented out"
expect_mariadb_listening_on all
mysql -h "$ip" -u"$ip_user" -p"$ip_pass" -N -B radius -e 'SELECT COUNT(*) FROM radacct' >/dev/null \
    || fail "the remote user cannot read the radius database over TCP"
[[ "$(db -e "SELECT COUNT(*) FROM mysql.user WHERE User='$default_user'")" -gt 1 ]] \
    || fail "the Sonar defaults user was not created for Sonar's egress IPs"

log "Genie: remove a remote user and disable remote access"
genie menu 2 menu 4 expect 'username you want to remove' type "$default_user" menu 1 menu 5 menu 4 eof -
grep -q 'User removed!' "$out" || fail "genie did not confirm the user removal"
[[ "$(db -e "SELECT COUNT(*) FROM mysql.user WHERE User='$default_user'")" -eq 0 ]] || fail "the removed user still exists for some hosts"
grep -Eq '^bind-address' /etc/mysql/mariadb.conf.d/50-server.cnf || fail "bind-address was not restored"
expect_mariadb_listening_on local

log "Genie: third party integration"
genie menu 3 menu 0 menu 1 menu 4 eof -
grep -q 'SUCCESS!' "$out" || fail "the third party integration did not report SUCCESS"
expect_freeradius_healthy
radtest_reply "$radius_user" "$radius_pass" "$secret" | grep -q 'Access-Accept' || fail "authentication broke after the third party integration"

log "Genie: remove the NAS"
genie menu 1 menu 1 expect 'NAS you want to remove' type "$ip" menu 3 menu 4 eof -
[[ "$(db radius -e "SELECT COUNT(*) FROM nas WHERE nasname='$ip'")" -eq 0 ]] || fail "the NAS row was not deleted"
expect_freeradius_healthy
radtest_reply "$radius_user" "$radius_pass" "$secret" | grep -q 'Access-Accept' && fail "the removed NAS can still authenticate"

log "PASS on Ubuntu $(. /etc/os-release; echo "$VERSION_ID")"
