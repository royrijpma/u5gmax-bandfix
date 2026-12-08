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

U5G_IP=$(timeout 30 mongo --quiet localhost:27117/ace \
    --eval 'var d=db.device.findOne({model:/^UMBBE/}); print(d ? d.ip : "null")' 2>/dev/null | tr -d '\r\n')
case "$U5G_IP" in
    ''|null) echo "Geen UMBBE-device in MongoDB gevonden." >&2; exit 1 ;;
esac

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

    section "UCG: device-document uit MongoDB (gemaskeerd)"
    timeout 30 mongo --quiet localhost:27117/ace \
        --eval 'printjson(db.device.findOne({model:/^UMBBE/}))' 2>&1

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
