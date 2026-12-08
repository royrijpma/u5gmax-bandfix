#!/bin/sh
# failover.sh: reproduce the U5G-Max "failover" data path on a Linux/OpenWrt SBC.
#
# The real modem (activate_mbb_network_inet_interface.sh, failover branch) builds a plain L3 GRE
# tunnel (gre1) from its LAN address to the gateway (UCG), and NATs everything that comes out of
# that tunnel to its cellular interface (wwan0). This script does the same with a configurable
# uplink (UPLINK_IF, e.g. the Starlink interface) instead of wwan0.
#
# Differences from the modem, all to keep a general-purpose SBC usable:
#   - every iptables rule lives in our own chains (U5G_*), jumped to from the built-in chains, so
#     "stop" removes exactly what "start" added;
#   - "policy FORWARD DROP" is emulated by a final DROP in U5G_FWD, which only sees traffic in/out of
#     the tunnel (set FORWARD_POLICY_DROP=1 to also set the real policy, like the modem);
#   - the uplink address is not assigned unless UPLINK_IP_ASSIGN=1 (an SBC normally has DHCP/WG).
#
# Usage: failover.sh [-c ENV_FILE] [--dry-run] start|stop|status|restart
# Env file (shell syntax): see failover.env.example. POSIX sh; needs ip (iproute2/ip-full),
# iptables (iptables-nft or legacy), optionally ip6tables and conntrack.

set -u

PROG=failover.sh
U5G_CHAINS4="filter:U5G_IN filter:U5G_FWD nat:U5G_PRE nat:U5G_POST mangle:U5G_MSS"
DRY=0
ENV_FILE=${FAILOVER_ENV:-}
CMD=""

usage() {
    echo "Usage: $PROG [-c ENV_FILE] [--dry-run] start|stop|status|restart" >&2
    exit 2
}

log() { echo "$PROG: $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--config) [ $# -ge 2 ] || usage; ENV_FILE=$2; shift 2 ;;
        -n|--dry-run) DRY=1; shift ;;
        -h|--help) usage ;;
        start|stop|status|restart) CMD=$1; shift ;;
        *) usage ;;
    esac
done
[ -n "$CMD" ] || usage

# --------------------------------------------------------------------------- helpers

# run CMD...: print in dry-run, execute otherwise
run() {
    if [ "$DRY" = 1 ]; then
        echo "$*"
        return 0
    fi
    "$@"
}

# must CMD...: like run, but abort the start (and clean up) on failure
must() {
    run "$@" && return 0
    log "ERROR: command failed: $*"
    [ "$DRY" = 1 ] || do_stop >/dev/null 2>&1
    exit 1
}

is_ipv4() {
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    _ifs=$IFS; IFS=.
    # shellcheck disable=SC2086
    set -- $1
    IFS=$_ifs
    for _o in "$@"; do [ "$_o" -le 255 ] || return 1; done
    return 0
}

# mask_to_prefix 255.255.255.252|30 -> 30
mask_to_prefix() {
    case "$1" in
        *.*)
            is_ipv4 "$1" || return 1
            _ifs=$IFS; IFS=.
            # shellcheck disable=SC2086
            set -- $1
            IFS=$_ifs
            _p=0; _end=0
            for _o in "$@"; do
                for _b in 128 64 32 16 8 4 2 1; do
                    if [ $((_o & _b)) -ne 0 ]; then
                        [ "$_end" = 0 ] || return 1   # non-contiguous mask
                        _p=$((_p + 1))
                    else
                        _end=1
                    fi
                done
            done
            echo "$_p" ;;
        *)
            echo "$1" | grep -Eq '^[0-9]{1,2}$' && [ "$1" -le 32 ] || return 1
            echo "$1" ;;
    esac
}

# network_of IP PREFIX -> network address
network_of() {
    _ifs=$IFS; IFS=.
    # shellcheck disable=SC2086
    set -- $1 "$2"
    IFS=$_ifs
    _ip=$(( ($1 << 24) | ($2 << 16) | ($3 << 8) | $4 ))
    _m=$(( (0xFFFFFFFF << (32 - $5)) & 0xFFFFFFFF ))
    [ "$5" -eq 0 ] && _m=0
    _n=$(( _ip & _m ))
    echo "$(( (_n >> 24) & 255 )).$(( (_n >> 16) & 255 )).$(( (_n >> 8) & 255 )).$(( _n & 255 ))"
}

# next_ip IP -> IP with last octet + 1 ("console uses the next address")
next_ip() {
    _last=${1##*.}
    [ "$_last" -lt 254 ] || return 1
    echo "${1%.*}.$((_last + 1))"
}

if_ipv4() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '$3 == "inet" { split($4, a, "/"); print a[1]; exit }'; }
if_gw()   { ip -4 route show default dev "$1" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }'; }
if_mtu()  { cat "/sys/class/net/$1/mtu" 2>/dev/null; }
have()    { command -v "$1" >/dev/null 2>&1; }

# cfg_get KEY FILE: value of KEY=VALUE from a running.cfg-style file
cfg_get() { sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n 1; }

# --------------------------------------------------------------------------- config

load_config() {
    if [ -z "$ENV_FILE" ]; then
        for _f in /etc/u5g-sim/failover.env "$(dirname "$0")/failover.env"; do
            [ -f "$_f" ] && { ENV_FILE=$_f; break; }
        done
    fi
    if [ -n "$ENV_FILE" ]; then
        [ -f "$ENV_FILE" ] || die "env file not found: $ENV_FILE"
        # shellcheck disable=SC1090
        . "$ENV_FILE"
    fi

    UPLINK_IF=${UPLINK_IF:-}
    LAN_IF=${LAN_IF:-}
    LAN_IP=${LAN_IP:-}
    GW_IP=${GW_IP:-}
    TUN_IF=${TUN_IF:-gre1}
    TUN_LOCAL_IP=${TUN_LOCAL_IP:-}
    TUN_NETMASK=${TUN_NETMASK:-}
    UPLINK_IP=${UPLINK_IP:-}
    UPLINK_NETMASK=${UPLINK_NETMASK:-}
    UPLINK_MTU=${UPLINK_MTU:-}
    GRE_MAX_MTU=${GRE_MAX_MTU:-1476}
    SET_UPLINK_MTU=${SET_UPLINK_MTU:-1}
    UPLINK_IP_ASSIGN=${UPLINK_IP_ASSIGN:-0}
    UPLINK_INPUT_DROP=${UPLINK_INPUT_DROP:-1}
    INBOUND_DNAT=${INBOUND_DNAT:-1}
    TUN_CREATE=${TUN_CREATE:-1}
    FORWARD_POLICY_DROP=${FORWARD_POLICY_DROP:-0}
    IPV6_MSS=${IPV6_MSS:-1}
    CONNTRACK_FLUSH=${CONNTRACK_FLUSH:-1}
    MBB_CFG=${MBB_CFG:-}
    STATE_DIR=${STATE_DIR:-/var/run/u5g-sim}
    STATE_FILE=$STATE_DIR/failover.state

    # Optional: take mode and tunnel address from a controller-style cfg (like /tmp/running.cfg)
    if [ -n "$MBB_CFG" ]; then
        [ -f "$MBB_CFG" ] || die "MBB_CFG not found: $MBB_CFG"
        _mode=$(cfg_get mbb.mode "$MBB_CFG")
        [ -n "$TUN_LOCAL_IP" ] || TUN_LOCAL_IP=$(cfg_get mbb.gre.tunnel.ip "$MBB_CFG")
        [ -n "$TUN_NETMASK" ] || TUN_NETMASK=$(cfg_get mbb.gre.tunnel.netmask "$MBB_CFG")
        if [ "$CMD" = start ] || [ "$CMD" = restart ]; then
            [ "$_mode" = failover ] || die "mbb.mode in $MBB_CFG is '${_mode:-unset}', not 'failover'"
        fi
    fi
}

# resolve: fill in auto values and validate; sets TUN_PREFIX, TUN_REMOTE_IP, TUN_SUBNET, MIN_MTU
resolve() {
    [ -n "$UPLINK_IF" ] || die "UPLINK_IF is not set"
    [ -n "$TUN_LOCAL_IP" ] || die "TUN_LOCAL_IP is not set (or mbb.gre.tunnel.ip in MBB_CFG)"
    [ -n "$TUN_NETMASK" ] || TUN_NETMASK=30
    is_ipv4 "$TUN_LOCAL_IP" || die "TUN_LOCAL_IP is not an IPv4 address: $TUN_LOCAL_IP"
    TUN_PREFIX=$(mask_to_prefix "$TUN_NETMASK") || die "bad TUN_NETMASK: $TUN_NETMASK"
    [ "$TUN_PREFIX" -le 30 ] || die "TUN_NETMASK /$TUN_PREFIX leaves no room for the remote tunnel address"
    TUN_REMOTE_IP=$(next_ip "$TUN_LOCAL_IP") || die "cannot derive remote tunnel IP from $TUN_LOCAL_IP"
    TUN_SUBNET=$(network_of "$TUN_LOCAL_IP" "$TUN_PREFIX")/$TUN_PREFIX
    [ "$(network_of "$TUN_REMOTE_IP" "$TUN_PREFIX")/$TUN_PREFIX" = "$TUN_SUBNET" ] || \
        die "remote tunnel IP $TUN_REMOTE_IP falls outside $TUN_SUBNET"

    if [ "$TUN_CREATE" = 1 ]; then
        [ -n "$LAN_IP" ] || { [ -n "$LAN_IF" ] && LAN_IP=$(if_ipv4 "$LAN_IF"); }
        [ -n "$GW_IP" ]  || { [ -n "$LAN_IF" ] && GW_IP=$(if_gw "$LAN_IF"); }
        is_ipv4 "$LAN_IP" || die "LAN_IP unknown: set LAN_IP or LAN_IF (with an IPv4 address)"
        is_ipv4 "$GW_IP"  || die "GW_IP unknown: set GW_IP or give LAN_IF a default route via the gateway"
    fi

    if [ -z "$UPLINK_IP" ]; then
        [ "$UPLINK_IP_ASSIGN" = 1 ] && die "UPLINK_IP_ASSIGN=1 needs UPLINK_IP"
        UPLINK_IP=$(if_ipv4 "$UPLINK_IF")
    fi
    is_ipv4 "$UPLINK_IP" || die "UPLINK_IP unknown: set UPLINK_IP or give $UPLINK_IF an IPv4 address"
    if [ "$UPLINK_IP_ASSIGN" = 1 ]; then
        UPLINK_PREFIX=$(mask_to_prefix "${UPLINK_NETMASK:-32}") || die "bad UPLINK_NETMASK: $UPLINK_NETMASK"
    fi

    # MIN_MTU = min(uplink MTU (default 1500), 1476) as on the modem in failover mode
    [ -n "$UPLINK_MTU" ] || UPLINK_MTU=1500
    echo "$UPLINK_MTU$GRE_MAX_MTU" | grep -Eq '^[0-9]+$' || die "UPLINK_MTU/GRE_MAX_MTU must be numbers"
    MIN_MTU=$UPLINK_MTU
    [ "$GRE_MAX_MTU" -lt "$MIN_MTU" ] && MIN_MTU=$GRE_MAX_MTU
    [ "$MIN_MTU" -ge 576 ] || die "MTU $MIN_MTU is too small"
}

# --------------------------------------------------------------------------- start

ipt()  { must iptables -w "$@"; }
ip6t() { must ip6tables -w "$@"; }

add_rules() {
    U=$UPLINK_IF T=$TUN_IF R=$TUN_REMOTE_IP L=$TUN_LOCAL_IP A=$UPLINK_IP

    for _c in $U5G_CHAINS4; do ipt -t "${_c%%:*}" -N "${_c#*:}"; done

    # INPUT: only replies may reach the SBC itself from the uplink
    if [ "$UPLINK_INPUT_DROP" = 1 ]; then
        ipt -A U5G_IN -i "$U" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        ipt -A U5G_IN -i "$U" -j DROP
        ipt -I INPUT 1 -i "$U" -j U5G_IN
    fi

    # nat PREROUTING: inbound to the uplink address goes to the gateway; hairpin from the tunnel too
    [ "$INBOUND_DNAT" = 1 ] && ipt -t nat -A U5G_PRE -i "$U" -d "$A" -j DNAT --to-destination "$R"
    ipt -t nat -A U5G_PRE -i "$T" -s "$R" -d "$A" -j DNAT --to-destination "$R"
    ipt -t nat -I PREROUTING 1 -j U5G_PRE

    # nat POSTROUTING
    ipt -t nat -A U5G_POST -o "$T" -s "$R" -d "$R" -j SNAT --to-source "$L"
    ipt -t nat -A U5G_POST -o "$U" -s "$R" -j SNAT --to-source "$A"
    ipt -t nat -A U5G_POST -o "$U" -s "$TUN_SUBNET" -j MASQUERADE
    ipt -t nat -I POSTROUTING 1 -j U5G_POST

    # FORWARD (only tunnel traffic is jumped here; final DROP stands in for "policy FORWARD DROP")
    ipt -A U5G_FWD -i "$U" -o "$T" -d "$R" -j ACCEPT
    ipt -A U5G_FWD -i "$T" -o "$U" -s "$R" -j ACCEPT
    ipt -A U5G_FWD -i "$T" -o "$T" -j ACCEPT
    ipt -A U5G_FWD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ipt -A U5G_FWD -i "$T" -o "$U" -j ACCEPT
    ipt -A U5G_FWD -j DROP
    ipt -I FORWARD 1 -o "$T" -j U5G_FWD
    ipt -I FORWARD 1 -i "$T" -j U5G_FWD

    # mangle FORWARD: MSS
    ipt -t mangle -A U5G_MSS -i "$U" -o "$T" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss $((MIN_MTU - 40))
    ipt -t mangle -A U5G_MSS -i "$T" -o "$U" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
    ipt -t mangle -I FORWARD 1 -j U5G_MSS

    if [ "$IPV6_MSS" = 1 ] && { [ "$DRY" = 1 ] || have ip6tables; }; then
        ip6t -t mangle -N U5G_MSS
        ip6t -t mangle -A U5G_MSS -i "$U" -o "$T" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss $((MIN_MTU - 60))
        ip6t -t mangle -A U5G_MSS -i "$T" -o "$U" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        ip6t -t mangle -I FORWARD 1 -j U5G_MSS
    fi

    if [ "$FORWARD_POLICY_DROP" = 1 ]; then
        ipt -P FORWARD DROP
    fi
}

do_start() {
    resolve
    if [ "$DRY" != 1 ]; then
        [ "$(id -u)" = 0 ] || die "must run as root (or use --dry-run)"
        have ip || die "ip (iproute2 / ip-full) not found"
        have iptables || die "iptables not found"
        ip link show "$UPLINK_IF" >/dev/null 2>&1 || die "uplink interface $UPLINK_IF does not exist"
        if [ "$TUN_CREATE" != 1 ]; then
            ip link show "$TUN_IF" >/dev/null 2>&1 || die "TUN_CREATE=0 but $TUN_IF does not exist"
        fi
        [ -f "$STATE_FILE" ] && do_stop >/dev/null 2>&1   # idempotent: start from a clean slate
        _old_mtu=$(if_mtu "$UPLINK_IF")
        _old_policy=$(iptables -w -S FORWARD 2>/dev/null | awk '$1 == "-P" { print $3; exit }')
        mkdir -p "$STATE_DIR"
    else
        echo "# $PROG start (dry-run): tunnel $TUN_IF $TUN_LOCAL_IP/$TUN_PREFIX -> remote $TUN_REMOTE_IP, uplink $UPLINK_IF ($UPLINK_IP), MIN_MTU $MIN_MTU"
        _old_mtu=""; _old_policy=""
    fi

    # Write state first so a failed start can still be cleaned up by stop
    if [ "$DRY" != 1 ]; then
        cat > "$STATE_FILE" <<EOF
S_TUN_IF='$TUN_IF'
S_TUN_CREATE='$TUN_CREATE'
S_TUN_ADDR='$TUN_LOCAL_IP/$TUN_PREFIX'
S_UPLINK_IF='$UPLINK_IF'
S_UPLINK_ADDR='$( [ "$UPLINK_IP_ASSIGN" = 1 ] && echo "$UPLINK_IP/$UPLINK_PREFIX")'
S_OLD_MTU='$( [ "$SET_UPLINK_MTU" = 1 ] && echo "$_old_mtu")'
S_OLD_POLICY='$( [ "$FORWARD_POLICY_DROP" = 1 ] && echo "$_old_policy")'
EOF
    fi

    if [ "$DRY" = 1 ]; then
        echo "sysctl -w net.ipv4.ip_forward=1"
    else
        echo 1 > /proc/sys/net/ipv4/ip_forward || { log "ERROR: cannot enable IPv4 forwarding"; do_stop >/dev/null 2>&1; exit 1; }
    fi

    # Tunnel: plain L3 GRE, like the modem (not gretap)
    if [ "$TUN_CREATE" = 1 ]; then
        must ip tunnel add "$TUN_IF" mode gre remote "$GW_IP" local "$LAN_IP" ttl 255
    fi
    must ip link set "$TUN_IF" up
    must ip addr add "$TUN_LOCAL_IP/$TUN_PREFIX" dev "$TUN_IF"
    # Not in the modem script (the kernel default for GRE over a 1500 underlay is already 1476),
    # but needed when GRE runs over WireGuard or another smaller underlay.
    must ip link set "$TUN_IF" mtu "$MIN_MTU"

    if [ "$UPLINK_IP_ASSIGN" = 1 ]; then
        must ip addr add "$UPLINK_IP/$UPLINK_PREFIX" dev "$UPLINK_IF"
    fi
    if [ "$SET_UPLINK_MTU" = 1 ]; then
        must ip link set "$UPLINK_IF" mtu "$MIN_MTU"
    fi

    add_rules

    if [ "$CONNTRACK_FLUSH" = 1 ]; then
        if [ "$DRY" = 1 ]; then
            echo "conntrack -F"
        elif have conntrack; then
            conntrack -F >/dev/null 2>&1 || true
        else
            log "WARNING: conntrack not installed, existing connections are not flushed"
        fi
    fi
    [ "$DRY" = 1 ] || log "started: $TUN_IF $TUN_LOCAL_IP/$TUN_PREFIX <-> $TUN_REMOTE_IP, NAT to $UPLINK_IF ($UPLINK_IP), MTU $MIN_MTU"
}

# --------------------------------------------------------------------------- stop

# del_jumps CMD TABLE: delete every rule in the built-in chains that jumps to a U5G_* chain
del_jumps() {
    "$1" -w -t "$2" -S 2>/dev/null | grep -E '^-A [A-Z]+ .*-j U5G_' | sed 's/^-A /-D /' | \
    while IFS= read -r _rule; do
        # shellcheck disable=SC2086
        "$1" -w -t "$2" $_rule
    done
}

do_stop() {
    S_TUN_IF=$TUN_IF S_TUN_CREATE=$TUN_CREATE S_UPLINK_IF=$UPLINK_IF
    S_TUN_ADDR="" S_UPLINK_ADDR="" S_OLD_MTU="" S_OLD_POLICY=""
    # shellcheck disable=SC1090
    [ -f "$STATE_FILE" ] && . "$STATE_FILE"

    if [ "$DRY" = 1 ]; then
        echo "# $PROG stop (dry-run): removes every rule that jumps to U5G_*, then the chains"
        echo "iptables -w -t filter -D INPUT -i $S_UPLINK_IF -j U5G_IN"
        echo "iptables -w -t filter -D FORWARD -i $S_TUN_IF -j U5G_FWD"
        echo "iptables -w -t filter -D FORWARD -o $S_TUN_IF -j U5G_FWD"
        echo "iptables -w -t nat -D PREROUTING -j U5G_PRE"
        echo "iptables -w -t nat -D POSTROUTING -j U5G_POST"
        echo "iptables -w -t mangle -D FORWARD -j U5G_MSS"
        for _c in $U5G_CHAINS4; do
            echo "iptables -w -t ${_c%%:*} -F ${_c#*:}"
            echo "iptables -w -t ${_c%%:*} -X ${_c#*:}"
        done
        echo "ip6tables -w -t mangle -D FORWARD -j U5G_MSS"
        echo "ip6tables -w -t mangle -F U5G_MSS"
        echo "ip6tables -w -t mangle -X U5G_MSS"
        if [ "$S_TUN_CREATE" = 1 ]; then
            echo "ip tunnel del $S_TUN_IF"
        else
            echo "ip addr flush dev $S_TUN_IF"
        fi
        return 0
    fi

    [ "$(id -u)" = 0 ] || die "must run as root (or use --dry-run)"
    for _t in filter nat mangle; do del_jumps iptables "$_t"; done
    for _c in $U5G_CHAINS4; do
        iptables -w -t "${_c%%:*}" -F "${_c#*:}" 2>/dev/null
        iptables -w -t "${_c%%:*}" -X "${_c#*:}" 2>/dev/null
    done
    if have ip6tables; then
        del_jumps ip6tables mangle
        ip6tables -w -t mangle -F U5G_MSS 2>/dev/null
        ip6tables -w -t mangle -X U5G_MSS 2>/dev/null
    fi
    [ -n "$S_OLD_POLICY" ] && iptables -w -P FORWARD "$S_OLD_POLICY"

    if ip link show "$S_TUN_IF" >/dev/null 2>&1; then
        if [ "$S_TUN_CREATE" = 1 ]; then
            ip tunnel del "$S_TUN_IF" 2>/dev/null || ip link del "$S_TUN_IF" 2>/dev/null
        elif [ -n "$S_TUN_ADDR" ]; then
            ip addr del "$S_TUN_ADDR" dev "$S_TUN_IF" 2>/dev/null
        fi
    fi
    [ -n "$S_UPLINK_ADDR" ] && ip addr del "$S_UPLINK_ADDR" dev "$S_UPLINK_IF" 2>/dev/null
    [ -n "$S_OLD_MTU" ] && ip link set "$S_UPLINK_IF" mtu "$S_OLD_MTU" 2>/dev/null
    rm -f "$STATE_FILE"
    have conntrack && [ "$CONNTRACK_FLUSH" = 1 ] && conntrack -F >/dev/null 2>&1
    log "stopped"
    return 0
}

# --------------------------------------------------------------------------- status

do_status() {
    if [ -f "$STATE_FILE" ]; then
        echo "state: active ($STATE_FILE)"
        sed 's/^/  /' "$STATE_FILE"
    else
        echo "state: inactive"
    fi
    if [ "$DRY" = 1 ]; then
        resolve
        echo "config: tunnel $TUN_IF $TUN_LOCAL_IP/$TUN_PREFIX remote-tun $TUN_REMOTE_IP subnet $TUN_SUBNET"
        echo "config: gre local ${LAN_IP:-?} remote ${GW_IP:-?}, uplink $UPLINK_IF $UPLINK_IP, MIN_MTU $MIN_MTU"
        return 0
    fi
    echo "--- tunnel"
    ip -d addr show dev "$TUN_IF" 2>/dev/null || echo "  $TUN_IF: not present"
    echo "--- uplink"
    ip -4 addr show dev "$UPLINK_IF" 2>/dev/null || echo "  $UPLINK_IF: not present"
    for _c in $U5G_CHAINS4; do
        echo "--- iptables -t ${_c%%:*} ${_c#*:}"
        iptables -w -t "${_c%%:*}" -L "${_c#*:}" -v -n 2>/dev/null || echo "  (missing)"
    done
    if have ip6tables; then
        echo "--- ip6tables -t mangle U5G_MSS"
        ip6tables -w -t mangle -L U5G_MSS -v -n 2>/dev/null || echo "  (missing)"
    fi
    [ -f "$STATE_FILE" ]
}

# --------------------------------------------------------------------------- main

load_config
case "$CMD" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) [ "$DRY" = 1 ] || do_stop >/dev/null 2>&1; do_start ;;
    status)  do_status ;;
esac
