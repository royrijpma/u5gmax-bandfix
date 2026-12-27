#!/bin/bash
# capture.sh: collect (read-only) everything needed to imitate a U5G-Max.
# Run this on the Cloud Gateway (UCG), after installing u5gmax-bandfix.
# Nothing is changed on the UCG or the modem. Check the result before you
# share it: passwords, keys and long digit sequences are masked, but
# automatic redaction is never watertight.

set -uo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-bandfix"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
OUT="$DATA_DIR/capture-$(date +%Y%m%d-%H%M%S).txt"

[ -f "$CONFIG" ] || { echo "No config at $CONFIG: is u5gmax-bandfix installed?" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONFIG"

# Modem IP: UniFi database (MongoDB or PostgreSQL, through the shared helper), otherwise last_ip.txt
# shellcheck disable=SC2034  # TMP_DIR is used by u5gmax-db.sh
TMP_DIR="$DATA_DIR/tmp"
U5G_IP=""
if [ -f "$DATA_DIR/u5gmax-db.sh" ]; then
    # shellcheck source=/dev/null
    . "$DATA_DIR/u5gmax-db.sh"
    if db_get_modem_ip; then
        U5G_IP="$DB_RESULT"
    else
        echo "Database lookup failed ($DB_ERROR), using last_ip.txt." >&2
    fi
else
    db_dump_modem_device() { echo "(u5gmax-db.sh is missing: run 'u5gmax-bandfix update')"; }
fi
if [ -z "$U5G_IP" ] && [ -f "$DATA_DIR/last_ip.txt" ]; then
    U5G_IP=$(tr -d '\r\n' < "$DATA_DIR/last_ip.txt")
fi
printf '%s' "$U5G_IP" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || {
    echo "No modem IP: not found in the database and no valid last_ip.txt." >&2; exit 1; }

SSH_OPTS="-i $SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN_HOSTS"

# Mask secrets and identifiers in everything we write
redact() {
    sed -E \
        -e 's/("?[A-Za-z_]*(pass|key|secret|token|psk|iccid|imei|imsi|serial)[A-Za-z_]*"?[[:space:]]*[:=][[:space:]]*)("[^"]*"|[^,[:space:]}]+)/\1"<REDACTED>"/Ig' \
        -e 's/[0-9]{15,22}/<DIGITS>/g'
}

section() { printf '\n===== %s =====\n' "$1"; }

modem() { # modem <command...>
    # shellcheck disable=SC2086
    timeout 30 ssh $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$@" 2>&1 || echo "(exit $?)"
}

ctl() { # ctl '<json>'
    printf '%s\n' "$1" | timeout 30 ssh $SSH_OPTS "${SSH_USER}@${U5G_IP}" uiwwand-ctl 2>&1 || echo "(exit $?)"
}

{
    echo "u5gmax-bandfix capture of $(date -u '+%Y-%m-%d %H:%M:%SZ')"

    section "UCG: device document from the UniFi database (masked)"
    db_dump_modem_device 2>&1

    section "UCG: WAN/network config around the modem"
    ip -br addr 2>&1
    ip route 2>&1
    ip neigh 2>&1 | grep -F "$U5G_IP"

    section "Modem: identity and firmware"
    modem 'cat /etc/os-release /etc/version /etc/board.info 2>/dev/null; uname -a; uptime'
    modem 'info 2>/dev/null'

    section "Modem: network"
    modem 'ip -br addr; ip route; cat /proc/net/dev'

    section "Modem: processes and UniFi tools"
    modem 'ps w 2>/dev/null || ps'
    modem 'ls -l /usr/bin /usr/sbin /bin /sbin 2>/dev/null | grep -iE "uiww|mca|ubnt|unifi|qmi|mbim|wwan"'
    modem 'cat /etc/persistent/cfg/mgmt 2>/dev/null'

    section "Modem: inform payload (mca-dump)"
    modem 'mca-dump 2>/dev/null'

    section "Modem: uiwwand-ctl (read-only)"
    ctl '{"method":"get-sim-state"}'
    ctl '{"method":"get-radio-status"}'
    ctl '{"method":"get-radio-pref","params":{"iccid":"0"}}'
    ctl '{"method":"get-modem-info"}'
    ctl '{"method":"get-wan-status"}'
    ctl '{"method":"help"}'
} 2>&1 | redact > "$OUT"

chmod 600 "$OUT"
echo "Done: $OUT"
echo "Read through the file for remaining secrets before you share it."
