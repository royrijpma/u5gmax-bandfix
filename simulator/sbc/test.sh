#!/bin/bash
# test.sh: tests for the SBC simulator pieces (fake uiwwand-ctl/uiconnmon-ctl and failover.sh).
#   ./test.sh            all tests; the netns test runs only as root with working `ip netns`
#   ./test.sh --no-netns skip the network-namespace test
# Exit code 0 when everything that ran passed.

set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=$(mktemp -d)
NETNS=1
[ "${1:-}" = "--no-netns" ] && NETNS=0
PASS=0 FAIL=0 SKIP=0
ICCID=8931000000000000001

ok()   { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
skip() { SKIP=$((SKIP + 1)); echo "  skip $*"; }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

cleanup() {
    netns_cleanup 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

export U5G_SIM_STATE="$WORK/state.json"
unset SIM_REREG_DELAY SIM_EMPTY U5G_SIM_UPLINK_IF
CTL="$HERE/uiwwand-ctl"
ctl() { printf '%s\n' "$1" | "$CTL"; }
# jget JSON PYEXPR: evaluate a python expression on the parsed JSON (variable d)
jget() { printf '%s' "$1" | python3 -c "import json,sys; d=json.load(sys.stdin); print($2)"; }

# ---------------------------------------------------------------------------
echo "== syntax"
check "bash -n test.sh" bash -n "$HERE/test.sh"
check "sh -n failover.sh" sh -n "$HERE/failover.sh"
check "sh -n uiconnmon-ctl" sh -n "$HERE/uiconnmon-ctl"
check "python3 compiles uiwwand-ctl" python3 -c "import sys; compile(open(sys.argv[1]).read(), sys.argv[1], 'exec')" "$CTL"
check "fixture is valid JSON" python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$HERE/fixtures/state.json"
if command -v shellcheck >/dev/null 2>&1; then
    check "shellcheck failover.sh uiconnmon-ctl" shellcheck -s sh "$HERE/failover.sh" "$HERE/uiconnmon-ctl"
    check "shellcheck test.sh" shellcheck -s bash "$HERE/test.sh"
else
    skip "shellcheck not installed"
fi

# ---------------------------------------------------------------------------
echo "== fake uiwwand-ctl: defaults"
r=$(ctl '{"method":"get-sim-state"}')
check "get-sim-state iccid" [ "$(jget "$r" "d['result']['iccid']")" = "$ICCID" ]
check "state file seeded from fixture" [ -f "$U5G_SIM_STATE" ]
r=$(ctl '{"method":"get-radio-pref","params":{"iccid":"'$ICCID'"}}')
check "get-radio-pref default lte_band" [ "$(jget "$r" "d['result']['lte_band']")" = "1,3,7,32,38" ]
check "get-radio-pref default mode" [ "$(jget "$r" "d['result']['mode']")" = "5gnr,lte" ]
r=$(ctl '{"method":"get-radio-status"}')
check "get-radio-status rat 5G" [ "$(jget "$r" "d['result']['rat-mode-active']")" = "5G" ]
check "get-radio-status ca-nr primary n78" [ "$(jget "$r" "d['result']['ca-nr'][0]['band']")" = 78 ]
check "get-state ready" [ "$(jget "$(ctl '{"method":"get-state"}')" "d['result']['state']")" = ready ]
check "get-modem-state available" [ "$(jget "$(ctl '{"method":"get-modem-state"}')" "d['result']['available']")" = True ]
check "get-sim-config primary slot" [ "$(jget "$(ctl '{"method":"get-sim-config"}')" "d['result']['primary-slot-id']")" = 1 ]
r=$(ctl '{"method":"get-ip-settings"}')
check "get-ip-settings keys" [ "$(jget "$r" "','.join(sorted(d['result']))")" = "ipv4-address,ipv4-gateway,ipv4-netmask,ipv4-primary-dns,ipv4-secondary-dns,mtu" ]
r=$(ctl '{"method":"get-ipv6-settings"}')
check "get-ipv6-settings keys" [ "$(jget "$r" "','.join(sorted(d['result']))")" = "ipv6-address,ipv6-primary-dns,ipv6-secondary-dns,ipv6-ui-address,ipv6-ui-prefix,mtu" ]
check "network-reattach" [ "$(ctl '{"method":"network-reattach"}')" = '{"result":{}}' ]
check "unknown method -> error -1" [ "$(ctl '{"method":"does-not-exist"}')" = '{"error":-1}' ]
check "garbage input -> error -1" [ "$(ctl 'not json')" = '{"error":-1}' ]
check "get-radio-pref wrong iccid -> error" [ "$(ctl '{"method":"get-radio-pref","params":{"iccid":"1"}}')" = '{"error":-1}' ]
check "method as argument" [ "$("$CTL" get-modem-state)" = '{"result":{"available":true}}' ]
check "two requests -> two lines" [ "$(printf '%s\n%s\n' '{"method":"get-state"}' '{"method":"get-modem-state"}' | "$CTL" | wc -l)" -eq 2 ]
check "SIM_EMPTY=1 prints nothing" [ -z "$(printf '%s\n' '{"method":"get-state"}' | SIM_EMPTY=1 "$CTL")" ]
r=$("$HERE/uiconnmon-ctl" get-status)
check "uiconnmon-ctl get-status (arg)" [ "$(jget "$r" "d['result']['ipv4-overall']")" = success ]
r=$(printf '%s\n' '{"method":"get-status"}' | "$HERE/uiconnmon-ctl")
check "uiconnmon-ctl get-status (stdin)" [ "$(jget "$r" "d['result']['state']")" = monitoring ]
check "uiconnmon-ctl unknown -> error" [ "$("$HERE/uiconnmon-ctl" get-foo)" = '{"error":-1}' ]

echo "== fake uiwwand-ctl: set-radio-pref"
r=$(ctl '{"method":"set-radio-pref","params":{"iccid":"'$ICCID'","mode":"5gnr,lte","lte_band":"1,3,7,20,28","nr5g_sa_band":"28","nr5g_nsa_band":"1,28"}}')
check "set-radio-pref answers {\"result\":{}}" [ "$r" = '{"result":{}}' ]
r=$(ctl '{"method":"get-radio-pref","params":{"iccid":"'$ICCID'"}}')
check "get-radio-pref follows lte_band" [ "$(jget "$r" "d['result']['lte_band']")" = "1,3,7,20,28" ]
check "get-radio-pref follows nsa" [ "$(jget "$r" "d['result']['nr5g_nsa_band']")" = "1,28" ]
check "get-radio-pref follows sa" [ "$(jget "$r" "d['result']['nr5g_sa_band']")" = "28" ]
r=$(ctl '{"method":"get-radio-status"}')
check "ca-lte bands within lte_band" [ "$(jget "$r" "all(c['band'] in (1,3,7,20,28) for c in d['result']['ca-lte'])")" = True ]
check "ca-nr bands within nsa" [ "$(jget "$r" "bool(d['result']['ca-nr']) and all(c['band'] in (1,28) for c in d['result']['ca-nr'])")" = True ]
check "band-class follows NR primary" [ "$(jget "$r" "d['result']['band-class'] == 'n%d' % d['result']['ca-nr'][0]['band']")" = True ]

ctl '{"method":"set-radio-pref","params":{"iccid":"'$ICCID'","mode":"lte","lte_band":"20"}}' >/dev/null
r=$(ctl '{"method":"get-radio-status"}')
check "mode lte -> no NR carriers, LTE only on b20" [ "$(jget "$r" "(d['result']['ca-nr'], d['result']['rat-mode-active'], [c['band'] for c in d['result']['ca-lte']])")" = "([], 'LTE', [20])" ]
r=$(ctl '{"method":"get-radio-pref","params":{"iccid":"'$ICCID'"}}')
check "partial set keeps other band lists" [ "$(jget "$r" "d['result']['nr5g_nsa_band']")" = "1,28" ]

check "unsupported band -> error" [ "$(ctl '{"method":"set-radio-pref","params":{"iccid":"'$ICCID'","lte_band":"1,999"}}')" = '{"error":-1}' ]
check "bad mode -> error" [ "$(ctl '{"method":"set-radio-pref","params":{"iccid":"'$ICCID'","mode":"6g"}}')" = '{"error":-1}' ]
check "wrong iccid -> error" [ "$(ctl '{"method":"set-radio-pref","params":{"iccid":"123","mode":"lte"}}')" = '{"error":-1}' ]

echo "== fake uiwwand-ctl: re-registration delay"
r=$(printf '%s\n' '{"method":"set-radio-pref","params":{"iccid":"'$ICCID'","mode":"5gnr,lte","lte_band":"3","nr5g_sa_band":"78","nr5g_nsa_band":"78"}}' | SIM_REREG_DELAY=2 "$CTL")
r=$(ctl '{"method":"get-radio-status"}')
check "during re-registration: no coverage" [ "$(jget "$r" "(d['result']['has-coverage'], d['result']['ca-lte'])")" = "(False, [])" ]
sleep 2.2
r=$(ctl '{"method":"get-radio-status"}')
check "after re-registration: b3 + n78" [ "$(jget "$r" "([c['band'] for c in d['result']['ca-lte']], [c['band'] for c in d['result']['ca-nr']])")" = "([3, 3], [78])" ]

echo "== band-fix.sh call sequence against the fake"
rm -f "$U5G_SIM_STATE"
# check_compliance() python body, taken verbatim from band-fix.sh
sed -n "/^check_compliance()/,/^}/p" "$REPO/band-fix.sh" | sed -n "/<< 'PYEOF'/,/^PYEOF/p" | sed '1d;$d' > "$WORK/compliance.py"
check "extracted check_compliance from band-fix.sh" grep -q 'actual_mode' "$WORK/compliance.py"
LTE_REQUIRED="1,3,7,20,28" NR5G_SA_REQUIRED="1,28,78" NR5G_NSA_REQUIRED="1,28,78"
sim=$(ctl '{"method":"get-sim-state"}')
bf_iccid=$(printf '%s' "$sim" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])")
check "band-fix ICCID parse + regex" bash -c "printf '%s' '$bf_iccid' | grep -qE '^[0-9]{18,20}$'"
# band-fix reads the live form first (no params), see _get_radio_pref in band-fix.sh
cur=$(printf '{"method":"get-radio-pref"}\n' | "$CTL")
check "live get-radio-pref has mode and no iccid" [ "$(jget "$cur" "d['result']['mode']")" = "5gnr,lte" ]
check "live get-radio-pref has lte_band" [ "$(jget "$cur" "d['result']['lte_band']")" = "1,3,7,32,38" ]
check "live get-radio-pref has no iccid key" [ "$(jget "$cur" "'iccid' in d['result']")" = "False" ]
rat=$(printf '%s\n' '{"method":"get-radio-status"}' | "$CTL" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('result',{}).get('rat-mode-active',''))")
check "band-fix RAT parse (not WCDMA)" [ "$rat" = 5G ]
mism=$(python3 "$WORK/compliance.py" "$cur" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED")
check "band-fix sees default config as non-compliant" [ -n "$mism" ]
payload=$(printf '{"method":"set-radio-pref","params":{"iccid":"%s","mode":"5gnr,lte","lte_band":"%s","nr5g_sa_band":"%s","nr5g_nsa_band":"%s"}}' \
    "$bf_iccid" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED")
res=$(printf '%s\n' "$payload" | "$CTL")
check "band-fix success grep '\"result\":{}'" bash -c "echo '$res' | grep -q '\"result\":{}'"
ver=$(printf '{"method":"get-radio-pref"}\n' | "$CTL")
check "band-fix verify (live form): compliant" [ -z "$(python3 "$WORK/compliance.py" "$ver" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED")" ]
res=$(printf '%s\n' '{"method":"set-radio-pref","params":{"iccid":"'"$bf_iccid"'","mode":"5gnr,lte"}}' | "$CTL")
check "band-fix WCDMA recovery call (mode only)" bash -c "echo '$res' | grep -q '\"result\":{}'"

# ---------------------------------------------------------------------------
echo "== failover.sh --dry-run"
cat > "$WORK/f.env" <<'EOF'
UPLINK_IF=wan0
LAN_IF=lan0
LAN_IP=192.168.1.50
GW_IP=192.168.1.1
TUN_LOCAL_IP=10.255.0.1
TUN_NETMASK=255.255.255.252
UPLINK_IP=203.0.113.2
UPLINK_MTU=1500
EOF
out=$("$HERE/failover.sh" -c "$WORK/f.env" --dry-run start)
check "dry-run start exit 0" [ $? -eq 0 ]
expect() { if grep -qxF -- "$1" <<<"$out"; then ok "has: $1"; else bad "missing: $1"; fi; }
expect "ip tunnel add gre1 mode gre remote 192.168.1.1 local 192.168.1.50 ttl 255"
expect "ip link set gre1 up"
expect "ip addr add 10.255.0.1/30 dev gre1"
expect "ip link set wan0 mtu 1476"
expect "iptables -w -A U5G_IN -i wan0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
expect "iptables -w -A U5G_IN -i wan0 -j DROP"
expect "iptables -w -t nat -A U5G_PRE -i wan0 -d 203.0.113.2 -j DNAT --to-destination 10.255.0.2"
expect "iptables -w -t nat -A U5G_PRE -i gre1 -s 10.255.0.2 -d 203.0.113.2 -j DNAT --to-destination 10.255.0.2"
expect "iptables -w -t nat -A U5G_POST -o gre1 -s 10.255.0.2 -d 10.255.0.2 -j SNAT --to-source 10.255.0.1"
expect "iptables -w -t nat -A U5G_POST -o wan0 -s 10.255.0.2 -j SNAT --to-source 203.0.113.2"
expect "iptables -w -t nat -A U5G_POST -o wan0 -s 10.255.0.0/30 -j MASQUERADE"
expect "iptables -w -A U5G_FWD -i wan0 -o gre1 -d 10.255.0.2 -j ACCEPT"
expect "iptables -w -A U5G_FWD -i gre1 -o wan0 -s 10.255.0.2 -j ACCEPT"
expect "iptables -w -A U5G_FWD -i gre1 -o gre1 -j ACCEPT"
expect "iptables -w -A U5G_FWD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
expect "iptables -w -A U5G_FWD -i gre1 -o wan0 -j ACCEPT"
expect "iptables -w -A U5G_FWD -j DROP"
expect "iptables -w -t mangle -A U5G_MSS -i wan0 -o gre1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1436"
expect "iptables -w -t mangle -A U5G_MSS -i gre1 -o wan0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
expect "ip6tables -w -t mangle -A U5G_MSS -i wan0 -o gre1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1416"
expect "conntrack -F"
# FORWARD ordering must match the modem: the final DROP comes last
fwd=$(grep -- '-A U5G_FWD' <<<"$out" | tail -n 1)
check "U5G_FWD ends with DROP" [ "$fwd" = "iptables -w -A U5G_FWD -j DROP" ]

out=$("$HERE/failover.sh" -c "$WORK/f.env" --dry-run stop)
expect "ip tunnel del gre1"
expect "iptables -w -t nat -X U5G_POST"

# MTU: WireGuard underlay and a small uplink
out=$(GRE_MAX_MTU=1396 "$HERE/failover.sh" -c "$WORK/f.env" --dry-run start 2>&1)
check "GRE_MAX_MTU=1396 (GRE over WireGuard) -> MSS 1356" grep -q -- "--set-mss 1356" <<<"$out"
printf 'UPLINK_MTU=1400\n' >> "$WORK/f.env"
out=$("$HERE/failover.sh" -c "$WORK/f.env" --dry-run start)
check "MIN_MTU = uplink MTU when smaller" grep -q -- "--set-mss 1360" <<<"$out"
sed -i '/^UPLINK_MTU=1400$/d' "$WORK/f.env"

# running.cfg-style input
cat > "$WORK/running.cfg" <<'EOF'
mbb.mode=failover
mbb.gre.tunnel.ip=10.200.0.5
mbb.gre.tunnel.netmask=255.255.255.252
EOF
grep -v '^TUN_' "$WORK/f.env" > "$WORK/f2.env"
echo "MBB_CFG=$WORK/running.cfg" >> "$WORK/f2.env"
out=$("$HERE/failover.sh" -c "$WORK/f2.env" --dry-run start)
expect "ip addr add 10.200.0.5/30 dev gre1"
expect "iptables -w -t nat -A U5G_POST -o wan0 -s 10.200.0.4/30 -j MASQUERADE"
sed -i 's/^mbb.mode=.*/mbb.mode=primary_internet/' "$WORK/running.cfg"
# fails_with TEXT ENV_FILE: dry-run start must fail and say TEXT
fails_with() { local e; e=$("$HERE/failover.sh" -c "$2" --dry-run start 2>&1) && return 1; grep -qF -- "$1" <<<"$e"; }
check "refuses mbb.mode=primary_internet" fails_with "not 'failover'" "$WORK/f2.env"
base='UPLINK_IF=wan0\nLAN_IP=192.168.1.50\nGW_IP=192.168.1.1\nUPLINK_IP=203.0.113.2\n'
printf '%bTUN_LOCAL_IP=10.0.0.254\nTUN_NETMASK=24\n' "$base" > "$WORK/f3.env"
check "rejects remote IP overflow (.254 -> .255)" fails_with "cannot derive remote tunnel IP" "$WORK/f3.env"
printf '%bTUN_LOCAL_IP=10.0.0.1\nTUN_NETMASK=32\n' "$base" > "$WORK/f3.env"
check "rejects /32 tunnel netmask" fails_with "leaves no room" "$WORK/f3.env"
printf '%bTUN_LOCAL_IP=10.0.0.3\nTUN_NETMASK=30\n' "$base" > "$WORK/f3.env"
check "rejects remote IP outside the subnet (.3/30 -> .4)" fails_with "falls outside" "$WORK/f3.env"
printf '%bTUN_LOCAL_IP=10.0.0.1\nTUN_NETMASK=255.0.255.0\n' "$base" > "$WORK/f3.env"
check "rejects non-contiguous netmask" fails_with "bad TUN_NETMASK" "$WORK/f3.env"
printf 'UPLINK_IF=wan0\nUPLINK_IP=203.0.113.2\nTUN_LOCAL_IP=10.0.0.1\n' > "$WORK/f4.env"
check "needs LAN_IP when LAN_IF is unset" fails_with "LAN_IP unknown" "$WORK/f4.env"
check "missing env file is an error" fails_with "env file not found" "$WORK/nope.env"
printf 'INBOUND_DNAT=0\nUPLINK_INPUT_DROP=0\nIPV6_MSS=0\n' >> "$WORK/f.env"
out=$("$HERE/failover.sh" -c "$WORK/f.env" --dry-run start)
check "switches: no inbound DNAT, no INPUT chain jump, no ip6tables" \
    bash -c "! grep -qE 'U5G_PRE -i wan0|INPUT|ip6tables' <<<'$out'"

# ---------------------------------------------------------------------------
echo "== failover.sh in network namespaces"
NS_UCG=u5gt-ucg-$$ NS_SBC=u5gt-sbc-$$ NS_NET=u5gt-net-$$
SRV_PIDS=""
netns_cleanup() {
    for p in $SRV_PIDS; do kill "$p" 2>/dev/null; done
    for n in "$NS_UCG" "$NS_SBC" "$NS_NET"; do
        ip netns pids "$n" 2>/dev/null | xargs -r kill 2>/dev/null
        ip netns del "$n" 2>/dev/null
    done
    return 0
}
inns() { local n=$1; shift; ip netns exec "$n" "$@"; }
# serve NS PORT: TCP server that answers every connection with the peer address
serve() {
    ip netns exec "$1" python3 -c '
import socket,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", int(sys.argv[1]))); s.listen(8)
while True:
    c,a=s.accept(); c.sendall(a[0].encode()); c.close()' "$2" >/dev/null 2>&1 &
    SRV_PIDS="$SRV_PIDS $!"
}
# peer_of NS HOST PORT: connect and print what the server saw as our address
peer_of() {
    inns "$1" python3 -c '
import socket,sys
try:
    s=socket.create_connection((sys.argv[1], int(sys.argv[2])), 3); print(s.recv(64).decode())
except OSError as e:
    print("ERR", e)' "$2" "$3"
}
rules_count() { { inns "$NS_SBC" iptables -S; inns "$NS_SBC" iptables -t nat -S; inns "$NS_SBC" iptables -t mangle -S; } 2>/dev/null | grep -c 'U5G_'; }

if [ "$NETNS" = 0 ]; then
    skip "netns test disabled (--no-netns)"
elif [ "$(id -u)" != 0 ] || ! command -v ip >/dev/null 2>&1 || ! ip netns add "$NS_SBC" 2>/dev/null; then
    skip "netns test needs root and working 'ip netns' (dry-run tests above still cover the rules)"
else
    ip netns add "$NS_UCG"; ip netns add "$NS_NET"
    ip link add lan0 netns "$NS_UCG" type veth peer name lan0 netns "$NS_SBC"
    ip link add wan0 netns "$NS_SBC" type veth peer name wan0 netns "$NS_NET"
    for n in "$NS_UCG" "$NS_SBC" "$NS_NET"; do inns "$n" ip link set lo up; done
    inns "$NS_UCG" ip addr add 192.168.1.1/24 dev lan0; inns "$NS_UCG" ip link set lan0 up
    inns "$NS_SBC" ip addr add 192.168.1.50/24 dev lan0; inns "$NS_SBC" ip link set lan0 up
    inns "$NS_SBC" ip addr add 203.0.113.2/24 dev wan0; inns "$NS_SBC" ip link set wan0 up
    inns "$NS_NET" ip addr add 203.0.113.1/24 dev wan0; inns "$NS_NET" ip link set wan0 up
    # SBC: internet via the uplink, plus a (worse) default via the UCG so GW_IP can be auto-detected
    inns "$NS_SBC" ip route add default via 203.0.113.1 dev wan0 metric 100
    inns "$NS_SBC" ip route add default via 192.168.1.1 dev lan0 metric 500

    # Real GRE if the kernel has it, otherwise a veth pair named like the tunnel
    if inns "$NS_UCG" ip tunnel add gre1 mode gre remote 192.168.1.50 local 192.168.1.1 ttl 255 2>/dev/null; then
        TUN_MODE=gre TUN_CREATE=1
    else
        TUN_MODE=veth TUN_CREATE=0
        ip link add gre1 netns "$NS_UCG" type veth peer name gre1 netns "$NS_SBC"
        skip "kernel has no GRE (ip_gre): using a veth pair named gre1 instead (NAT/forward path only)"
    fi
    inns "$NS_UCG" ip link set gre1 up
    inns "$NS_UCG" ip addr add 10.255.0.2/30 dev gre1
    inns "$NS_UCG" ip route add default via 10.255.0.1 dev gre1

    cat > "$WORK/ns.env" <<EOF
UPLINK_IF=wan0
LAN_IF=lan0
TUN_LOCAL_IP=10.255.0.1
TUN_NETMASK=255.255.255.252
TUN_CREATE=$TUN_CREATE
STATE_DIR=$WORK/run
EOF
    mtu_before=$(inns "$NS_SBC" cat /sys/class/net/wan0/mtu)
    inns "$NS_SBC" sh "$HERE/failover.sh" -c "$WORK/ns.env" start 2>"$WORK/start.err"
    rc=$?
    check "start ($TUN_MODE) exit 0" [ $rc -eq 0 ]
    [ $rc -eq 0 ] || sed 's/^/      /' "$WORK/start.err"
    n1=$(rules_count)
    check "U5G chains/jumps present ($n1 lines)" [ "$n1" -gt 20 ]
    check "uplink MTU set to 1476" [ "$(inns "$NS_SBC" cat /sys/class/net/wan0/mtu)" = 1476 ]
    check "tunnel address on gre1" bash -c "ip netns exec $NS_SBC ip -4 addr show dev gre1 | grep -q 10.255.0.1/30"
    if [ "$TUN_MODE" = gre ]; then
        check "gre1 auto endpoints (local 192.168.1.50 remote 192.168.1.1)" \
            bash -c "ip netns exec $NS_SBC ip -d link show gre1 | grep -q 'remote 192.168.1.1 local 192.168.1.50'"
    fi

    serve "$NS_NET" 8080
    serve "$NS_UCG" 9090
    sleep 0.5
    check "UCG -> internet is SNATed to the uplink IP" [ "$(peer_of "$NS_UCG" 203.0.113.1 8080)" = 203.0.113.2 ]
    check "internet -> uplink IP is DNATed to the UCG" [ "$(peer_of "$NS_NET" 203.0.113.2 9090)" = 203.0.113.1 ]
    check "UCG -> own public IP hairpins back (source = tunnel local IP)" [ "$(peer_of "$NS_UCG" 203.0.113.2 9090)" = 10.255.0.1 ]

    inns "$NS_SBC" sh "$HERE/failover.sh" -c "$WORK/ns.env" start 2>/dev/null
    check "start twice is idempotent (same rule count)" [ "$(rules_count)" = "$n1" ]
    check "status exit 0 while active" bash -c "ip netns exec $NS_SBC sh '$HERE/failover.sh' -c '$WORK/ns.env' status >/dev/null"

    inns "$NS_SBC" sh "$HERE/failover.sh" -c "$WORK/ns.env" stop 2>/dev/null
    check "stop removes all U5G rules" [ "$(rules_count)" = 0 ]
    check "stop restores uplink MTU" [ "$(inns "$NS_SBC" cat /sys/class/net/wan0/mtu)" = "$mtu_before" ]
    if [ "$TUN_MODE" = gre ]; then
        check "stop deletes gre1" bash -c "! ip netns exec $NS_SBC ip link show gre1 >/dev/null 2>&1"
    else
        check "stop removes the tunnel address" bash -c "! ip netns exec $NS_SBC ip -4 addr show dev gre1 | grep -q 10.255.0.1"
    fi
    check "status exit 1 when inactive" bash -c "! ip netns exec $NS_SBC sh '$HERE/failover.sh' -c '$WORK/ns.env' status >/dev/null"
    r=$(peer_of "$NS_UCG" 203.0.113.1 8080)
    check "no NAT after stop (got: ${r:0:30})" [ "$r" != 203.0.113.2 ]
    netns_cleanup
fi

echo
echo "passed: $PASS  failed: $FAIL  skipped: $SKIP"
[ "$FAIL" -eq 0 ]
