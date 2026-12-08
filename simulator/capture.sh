#!/bin/bash
# capture.sh: verzamel (read-only) alles wat nodig is om een U5G-Max na te bouwen.
# Draai dit op de Cloud Gateway (UCG), nadat u5gmax-bandfix is geinstalleerd.
# Er wordt niets gewijzigd op de UCG of de modem. Controleer het resultaat
# voordat je het deelt: wachtwoorden, keys en lange cijferreeksen worden
# gemaskeerd, maar een automatische redactie is nooit waterdicht.

set -uo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-bandfix"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
OUT="$DATA_DIR/capture-$(date +%Y%m%d-%H%M%S).txt"

[ -f "$CONFIG" ] || { echo "Geen config in $CONFIG: is u5gmax-bandfix geinstalleerd?" >&2; exit 1; }
# shellcheck disable=SC1090
. "$CONFIG"

# Modem-IP: UniFi-database (MongoDB of PostgreSQL, via de gedeelde helper), anders last_ip.txt
# shellcheck disable=SC2034  # TMP_DIR wordt gebruikt door u5gmax-db.sh
TMP_DIR="$DATA_DIR/tmp"
U5G_IP=""
if [ -f "$DATA_DIR/u5gmax-db.sh" ]; then
    # shellcheck source=/dev/null
    . "$DATA_DIR/u5gmax-db.sh"
    if db_get_modem_ip; then
        U5G_IP="$DB_RESULT"
    else
        echo "Database-lookup mislukt ($DB_ERROR), we gebruiken last_ip.txt." >&2
    fi
else
    db_dump_modem_device() { echo "(u5gmax-db.sh ontbreekt: draai 'u5gmax-bandfix update')"; }
fi
if [ -z "$U5G_IP" ] && [ -f "$DATA_DIR/last_ip.txt" ]; then
    U5G_IP=$(tr -d '\r\n' < "$DATA_DIR/last_ip.txt")
fi
printf '%s' "$U5G_IP" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || {
    echo "Geen modem-IP: niet in de database gevonden en geen geldige last_ip.txt." >&2; exit 1; }

SSH_OPTS="-i $SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN_HOSTS"

# Maskeer geheimen en identifiers in alles wat we wegschrijven
redact() {
    sed -E \
        -e 's/("?[A-Za-z_]*(pass|key|secret|token|psk|iccid|imei|imsi|serial)[A-Za-z_]*"?[[:space:]]*[:=][[:space:]]*)("[^"]*"|[^,[:space:]}]+)/\1"<REDACTED>"/Ig' \
        -e 's/[0-9]{15,22}/<DIGITS>/g'
}

section() { printf '\n===== %s =====\n' "$1"; }

modem() { # modem <commando...>
    # shellcheck disable=SC2086
    timeout 30 ssh $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$@" 2>&1 || echo "(exit $?)"
}

ctl() { # ctl '<json>'
    printf '%s\n' "$1" | timeout 30 ssh $SSH_OPTS "${SSH_USER}@${U5G_IP}" uiwwand-ctl 2>&1 || echo "(exit $?)"
}

{
    echo "capture van u5gmax-bandfix op $(date -u '+%Y-%m-%d %H:%M:%SZ')"

    section "UCG: device-document uit de UniFi-database (gemaskeerd)"
    db_dump_modem_device 2>&1

    section "UCG: wan/network-config rond de modem"
    ip -br addr 2>&1
    ip route 2>&1
    ip neigh 2>&1 | grep -F "$U5G_IP"

    section "Modem: identiteit en firmware"
    modem 'cat /etc/os-release /etc/version /etc/board.info 2>/dev/null; uname -a; uptime'
    modem 'info 2>/dev/null'

    section "Modem: netwerk"
    modem 'ip -br addr; ip route; cat /proc/net/dev'

    section "Modem: processen en uniFi-tools"
    modem 'ps w 2>/dev/null || ps'
    modem 'ls -l /usr/bin /usr/sbin /bin /sbin 2>/dev/null | grep -iE "uiww|mca|ubnt|unifi|qmi|mbim|wwan"'
    modem 'cat /etc/persistent/cfg/mgmt 2>/dev/null'

    section "Modem: inform-payload (mca-dump)"
    modem 'mca-dump 2>/dev/null'

    section "Modem: uiwwand-ctl (alleen lezen)"
    ctl '{"method":"get-sim-state"}'
    ctl '{"method":"get-radio-status"}'
    ctl '{"method":"get-radio-pref","params":{"iccid":"0"}}'
    ctl '{"method":"get-modem-info"}'
    ctl '{"method":"get-wan-status"}'
    ctl '{"method":"help"}'
} 2>&1 | redact > "$OUT"

chmod 600 "$OUT"
echo "Klaar: $OUT"
echo "Lees het bestand door op resterende geheimen voordat je het deelt."
