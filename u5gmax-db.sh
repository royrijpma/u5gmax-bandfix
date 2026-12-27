#!/bin/bash
# u5gmax-db.sh — shared database, modem and cron helpers for u5gmax-bandfix (sourced by the other scripts, not run on its own)
#
# Where UniFi keeps the modem IP and the device SSH credentials:
#   - Older UniFi Network: MongoDB on localhost:27117, database "ace"
#     (db.device {model:/^UMBBE/}.ip, db.setting {key:"mgmt"}.x_ssh_username / x_ssh_password). VERIFIED.
#   - Newer UniFi Network (java started with -Dunifi.active.db.mode=postgresql): PostgreSQL cluster "apps" on
#     port 5434, database "unifi-network", schema "config": config.device (model, ip, last_seen) and
#     config.setting (key, JSONB dynamic_part). Read as OS user postgres over the unix socket.
#     Reported working by volkermauel in pull request #6 on a UDM Pro Max (UniFi OS 6.0.17/6.0.19, Network
#     10.6.109). These are the defaults; everything can be overridden in the config.
#     `u5gmax-bandfix dbinfo` shows ports, processes, databases and tables when a lookup fails.
#
# Config variables (all optional, set them in /data/u5gmax-bandfix/config):
#   DB_BACKEND=auto|mongo|postgres|none   default auto: PostgreSQL when the Network process runs in
#               postgresql mode, else MongoDB when it answers, else PostgreSQL
#   MONGO_HOST=localhost  MONGO_PORT=27117  MONGO_DB=ace
#   PG_HOST     empty = psql default (unix socket); e.g. 127.0.0.1
#   PG_PORT     default 5434
#   PG_DB       default unifi-network
#   PG_USER     database user (psql -U) — or:
#   PG_OS_USER  run psql as this OS user over the unix socket (peer auth), default postgres when PG_USER is not set
#   PG_PASSWORD optional; handed to psql via the PGPASSWORD environment variable, never on a command line or in a log
#   PSQL_BIN    default: psql in PATH, else /usr/lib/postgresql/*/bin/psql
#   PG_PORT_CANDIDATES  ports dbinfo probes (default "5432 5434")
#   PG_QUERY_MODEM_IP / PG_QUERY_SSH_USER / PG_QUERY_SSH_PASS / PG_QUERY_DEVICE_DUMP
#               replace the default queries (each returns one value on the first line)
#   MODEM_MAC / MODEM_WAN_IFACE  for the neighbour-table fallback (see neigh_find_modem_ip)
#
# Return codes of db_get_* functions:
#   0  found (DB_RESULT, or DB_SSH_USER + DB_SSH_PASS)
#   1  database answered, but has no result (modem not adopted, setting missing)
#   2  database unavailable: not reachable, not configured, no client. Retrying will not help.
#   3  query failed, timed out or returned garbage. Retrying may help.
# DB_ERROR holds a short reason (never a password). DB_BACKEND_USED is mongo, postgres or none.
#
# All external commands run in the background with an explicit kill -9 (same pattern as _ssh_bg):
# `timeout` and signal-based timeouts are not reliable in the UCG Fiber cron environment.

DB_RESULT=""; DB_ERROR=""; DB_BACKEND_USED=""; DB_SSH_USER=""; DB_SSH_PASS=""
_DB_DETECTED=""; _DB_OUT=""; _DB_ERRTXT=""

# Default PostgreSQL queries (schema: see the header)
_DB_PG_DEFAULT_MODEM_IP="SELECT ip FROM config.device WHERE model LIKE 'UMBBE%' AND ip IS NOT NULL ORDER BY last_seen DESC NULLS LAST LIMIT 1"
_DB_PG_DEFAULT_SSH_USER="SELECT dynamic_part->>'x_ssh_username' FROM config.setting WHERE key = 'mgmt' LIMIT 1"
_DB_PG_DEFAULT_SSH_PASS="SELECT dynamic_part->>'x_ssh_password' FROM config.setting WHERE key = 'mgmt' LIMIT 1"
_DB_PG_DEFAULT_DEVICE_DUMP="SELECT row_to_json(d) FROM config.device d WHERE model LIKE 'UMBBE%' LIMIT 1"

_db_tmpdir() {
    local _d="${TMP_DIR:-${DATA_DIR:-/data/u5gmax-bandfix}/tmp}"
    mkdir -p "$_d" 2>/dev/null || true
    chmod 700 "$_d" 2>/dev/null || true
    printf '%s' "$_d"
}

_db_is_ipv4() {
    printf '%s' "$1" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'
}

# _db_bg <seconds> <outfile> <errfile> <command...> — run with guaranteed termination; 137 = killed (timeout)
_db_bg() {
    local _t="$1" _out="$2" _err="$3"; shift 3
    local _rc=0
    : > "$_out"; : > "$_err"
    "$@" < /dev/null > "$_out" 2> "$_err" &
    local _pid=$!
    ( sleep "$_t" && kill -9 "$_pid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null; wait "$_kpid" 2>/dev/null || true
    return $_rc
}

# _db_port_open <host> <port> — TCP connect test via bash /dev/tcp (5 s max)
_db_port_open() {
    local _h="$1" _p="$2" _rc=0
    ( exec 3<>"/dev/tcp/$_h/$_p" ) 2>/dev/null &
    local _pid=$!
    ( sleep 5 && kill -9 "$_pid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null; wait "$_kpid" 2>/dev/null || true
    return $_rc
}

_db_mongo_target() {
    printf '%s:%s/%s' "${MONGO_HOST:-localhost}" "${MONGO_PORT:-27117}" "${MONGO_DB:-ace}"
}

_db_psql_bin() {
    local _b
    if [ -n "${PSQL_BIN:-}" ]; then printf '%s' "$PSQL_BIN"; return 0; fi
    if command -v psql >/dev/null 2>&1; then command -v psql; return 0; fi
    for _b in /usr/lib/postgresql/*/bin/psql; do
        if [ -x "$_b" ]; then printf '%s' "$_b"; return 0; fi
    done
    return 1
}

# Fill in the PostgreSQL connection settings the config leaves empty
_db_pg_defaults() {
    PG_PORT="${PG_PORT:-5434}"
    PG_DB="${PG_DB:-unifi-network}"
    if [ -z "${PG_USER:-}" ] && [ -z "${PG_OS_USER:-}" ]; then PG_OS_USER="postgres"; fi
}

# Does the running Network process say it uses PostgreSQL? (mongod can still run briefly during updates,
# with old data in it, so this goes before the MongoDB check)
_db_unifi_in_pg_mode() {
    local _args
    _args=$(ps -eo args 2>/dev/null) || return 1
    case "$_args" in *-Dunifi.active.db.mode=postgresql*) return 0 ;; esac
    return 1
}

# Is MongoDB usable? Fast path: port open. Then a real ping, because /dev/tcp may be missing in some bash builds.
_db_mongo_available() {
    command -v mongo >/dev/null 2>&1 || return 1
    local _t _out _err
    if _db_port_open "${MONGO_HOST:-localhost}" "${MONGO_PORT:-27117}"; then return 0; fi
    _t=$(_db_tmpdir); _out="$_t/db_ping_$$_$RANDOM.txt"; _err="$_t/db_pingerr_$$_$RANDOM.txt"
    _db_bg 15 "$_out" "$_err" mongo --quiet "$(_db_mongo_target)" --eval 'print("u5g-ping-ok")' || true
    if grep -q 'u5g-ping-ok' "$_out" 2>/dev/null; then rm -f "$_out" "$_err"; return 0; fi
    rm -f "$_out" "$_err"
    return 1
}

# db_detect_backend — sets DB_BACKEND_USED; returns 0 when a backend can be queried, 2 (with DB_ERROR) otherwise
db_detect_backend() {
    DB_ERROR=""
    if [ -n "$_DB_DETECTED" ]; then DB_BACKEND_USED="$_DB_DETECTED"; return 0; fi
    local _mode="${DB_BACKEND:-auto}" _mongo_note=""
    case "$_mode" in
        none)
            DB_BACKEND_USED="none"; DB_ERROR="database lookups disabled (DB_BACKEND=none)"; return 2 ;;
        mongo)
            if ! command -v mongo >/dev/null 2>&1; then
                DB_BACKEND_USED="none"; DB_ERROR="DB_BACKEND=mongo, but no mongo client found"; return 2
            fi
            _DB_DETECTED="mongo"; DB_BACKEND_USED="mongo"; return 0 ;;
        postgres|postgresql) ;;
        *)
            if _db_unifi_in_pg_mode; then
                _mongo_note="UniFi Network runs in postgresql mode"
            elif _db_mongo_available; then _DB_DETECTED="mongo"; DB_BACKEND_USED="mongo"; return 0
            elif command -v mongo >/dev/null 2>&1; then
                _mongo_note="MongoDB not reachable on ${MONGO_HOST:-localhost}:${MONGO_PORT:-27117}"
            else
                _mongo_note="no mongo client"
            fi ;;
    esac
    # PostgreSQL
    _db_pg_defaults
    if ! _db_psql_bin >/dev/null; then
        DB_BACKEND_USED="none"
        DB_ERROR="${_mongo_note:+$_mongo_note; }no psql client found (set PSQL_BIN in config)"
        return 2
    fi
    _DB_DETECTED="postgres"; DB_BACKEND_USED="postgres"
    return 0
}

# Forget the detected backend (e.g. after the config changed)
db_reset() { _DB_DETECTED=""; DB_BACKEND_USED=""; }

# _db_mongo_eval <js> — sets _DB_OUT; returns 0 or 3 (DB_ERROR)
_db_mongo_eval() {
    local _js="$1" _t _out _err _rc=0
    _t=$(_db_tmpdir); _out="$_t/db_out_$$_$RANDOM.txt"; _err="$_t/db_err_$$_$RANDOM.txt"
    _db_bg 30 "$_out" "$_err" mongo --quiet "$(_db_mongo_target)" --eval "$_js" || _rc=$?
    _DB_OUT=$(tr -d '\r\n' < "$_out")
    _DB_ERRTXT=$(head -c 200 "$_err" | tr -cd '[:print:]')
    rm -f "$_out" "$_err"
    if [ "$_rc" -eq 137 ]; then DB_ERROR="MongoDB query timed out (30s)"; return 3; fi
    if [ "$_rc" -ne 0 ]; then DB_ERROR="MongoDB query failed (rc=$_rc)${_DB_ERRTXT:+: $_DB_ERRTXT}"; return 3; fi
    return 0
}

# _db_psql_exec <psql args...> — runs psql with the configured connection; PGPASSWORD only via the environment
_db_psql_exec() {
    local _bin
    _bin=$(_db_psql_bin) || return 127
    local -a _conn=(-X -A -t -q -v ON_ERROR_STOP=1)
    [ -n "${PG_HOST:-}" ] && _conn+=(-h "$PG_HOST")
    [ -n "${PG_PORT:-}" ] && _conn+=(-p "$PG_PORT")
    [ -n "${PG_USER:-}" ] && _conn+=(-U "$PG_USER")
    export PGCONNECT_TIMEOUT=10
    if [ -n "${PG_PASSWORD:-}" ]; then export PGPASSWORD="$PG_PASSWORD"; fi
    if [ -n "${PG_OS_USER:-}" ] && [ "$(id -un 2>/dev/null)" != "$PG_OS_USER" ]; then
        _db_as_user "$PG_OS_USER" "$_bin" "${_conn[@]}" "$@"
    else
        exec "$_bin" "${_conn[@]}" "$@"
    fi
}

# _db_as_user <user> <command...> — run as another OS user, keeping argv intact (runuser) or quoted (su)
_db_as_user() {
    local _u="$1"; shift
    if command -v runuser >/dev/null 2>&1; then
        exec runuser -u "$_u" -- "$@"
    fi
    local _cmd
    _cmd=$(printf '%q ' "$@")
    exec su -s /bin/sh "$_u" -c "$_cmd"
}

# _db_pg_query <sql> — sets _DB_OUT (first line); returns 0, 2 (no connection) or 3 (query failed); DB_ERROR
_db_pg_query() {
    local _sql="$1" _t _out _err _rc=0
    _t=$(_db_tmpdir); _out="$_t/db_out_$$_$RANDOM.txt"; _err="$_t/db_err_$$_$RANDOM.txt"
    _db_bg 30 "$_out" "$_err" _db_psql_exec -d "$PG_DB" -c "$_sql" || _rc=$?
    _DB_OUT=$(head -n 1 "$_out" | tr -d '\r')
    _DB_ERRTXT=$(head -n 2 "$_err" | tr -cd '[:print:] ' | head -c 200)
    rm -f "$_out" "$_err"
    local _hint=" — see 'u5gmax-bandfix dbinfo'"
    if [ "$_rc" -eq 137 ]; then DB_ERROR="PostgreSQL query timed out (30s)$_hint"; return 3; fi
    if [ "$_rc" -eq 2 ]; then      # psql exit status 2 = no connection to the server
        DB_ERROR="PostgreSQL not reachable (port $PG_PORT, db $PG_DB)${_DB_ERRTXT:+: $_DB_ERRTXT}"; return 2
    fi
    if [ "$_rc" -ne 0 ]; then DB_ERROR="PostgreSQL query failed (rc=$_rc)${_DB_ERRTXT:+: $_DB_ERRTXT}$_hint"; return 3; fi
    return 0
}

# db_get_modem_ip — DB_RESULT = IP of the U5G-Max (any UMBBE* model)
db_get_modem_ip() {
    DB_RESULT=""; DB_ERROR=""
    db_detect_backend || return 2
    local _rc=0 _v _q
    case "$DB_BACKEND_USED" in
        mongo)
            _db_mongo_eval 'var d=db.device.findOne({model:/^UMBBE/}); print(d ? d.ip : "null")' || _rc=$?
            ;;
        postgres)
            _q="${PG_QUERY_MODEM_IP:-$_DB_PG_DEFAULT_MODEM_IP}"
            _db_pg_query "$_q" || _rc=$?
            ;;
    esac
    [ "$_rc" -eq 0 ] || return "$_rc"
    _v=$(printf '%s' "$_DB_OUT" | tr -d '[:space:]')
    if [ -z "$_v" ] || [ "$_v" = "null" ]; then
        DB_ERROR="no U5G-Max (UMBBE*) found in $DB_BACKEND_USED"
        return 1
    fi
    if ! _db_is_ipv4 "$_v"; then
        DB_ERROR="$DB_BACKEND_USED returned something that is not an IPv4 address"
        return 3
    fi
    DB_RESULT="$_v"
    return 0
}

# db_get_ssh_creds — DB_SSH_USER / DB_SSH_PASS = device SSH credentials from UniFi (Settings → Device SSH)
db_get_ssh_creds() {
    DB_SSH_USER=""; DB_SSH_PASS=""; DB_ERROR=""
    db_detect_backend || return 2
    local _rc=0 _u="" _p="" _q
    case "$DB_BACKEND_USED" in
        mongo)
            _db_mongo_eval 'var s=db.setting.findOne({key:"mgmt"}); print(s ? s.x_ssh_username : "null")' || _rc=$?
            [ "$_rc" -eq 0 ] || return "$_rc"
            _u="$_DB_OUT"
            _db_mongo_eval 'var s=db.setting.findOne({key:"mgmt"}); print(s ? s.x_ssh_password : "null")' || _rc=$?
            [ "$_rc" -eq 0 ] || return "$_rc"
            _p="$_DB_OUT"
            ;;
        postgres)
            _q="${PG_QUERY_SSH_USER:-$_DB_PG_DEFAULT_SSH_USER}"
            _db_pg_query "$_q" || _rc=$?
            [ "$_rc" -eq 0 ] || return "$_rc"
            _u="$_DB_OUT"
            _q="${PG_QUERY_SSH_PASS:-$_DB_PG_DEFAULT_SSH_PASS}"
            _db_pg_query "$_q" || _rc=$?
            [ "$_rc" -eq 0 ] || return "$_rc"
            _p="$_DB_OUT"
            ;;
    esac
    if [ -z "$_u" ] || [ "$_u" = "null" ] || [ -z "$_p" ] || [ "$_p" = "null" ]; then
        DB_ERROR="no device SSH credentials found in $DB_BACKEND_USED (is device SSH enabled in UniFi?)"
        return 1
    fi
    if ! printf '%s' "$_u" | grep -qE '^[a-zA-Z0-9_-]{1,32}$'; then
        DB_ERROR="$DB_BACKEND_USED returned an SSH user with unexpected characters"
        return 3
    fi
    DB_SSH_USER="$_u"; DB_SSH_PASS="$_p"
    return 0
}

# db_dump_modem_device — prints the raw device record (for simulator/capture.sh; caller must redact)
db_dump_modem_device() {
    DB_ERROR=""
    db_detect_backend || { printf '(%s)\n' "$DB_ERROR"; return 2; }
    local _t _out _err _rc=0 _q
    _t=$(_db_tmpdir); _out="$_t/db_dump_$$_$RANDOM.txt"; _err="$_t/db_dumperr_$$_$RANDOM.txt"
    if [ "$DB_BACKEND_USED" = "mongo" ]; then
        _db_bg 30 "$_out" "$_err" mongo --quiet "$(_db_mongo_target)" --eval 'printjson(db.device.findOne({model:/^UMBBE/}))' || _rc=$?
    else
        _q="${PG_QUERY_DEVICE_DUMP:-$_DB_PG_DEFAULT_DEVICE_DUMP}"
        _db_bg 30 "$_out" "$_err" _db_psql_exec -d "$PG_DB" -c "$_q" || _rc=$?
    fi
    cat "$_out" "$_err"
    rm -f "$_out" "$_err"
    [ "$_rc" -eq 0 ] || printf '(query failed, rc=%s)\n' "$_rc"
    return 0
}

# db_status_line — one short line for headers: backend or why there is none
db_status_line() {
    if db_detect_backend; then
        if [ "$DB_BACKEND_USED" = "postgres" ]; then
            printf 'postgresql (port %s, db %s)' "${PG_PORT:-?}" "${PG_DB:-?}"
        else
            printf 'mongodb (%s)' "$(_db_mongo_target)"
        fi
    else
        printf 'unavailable'
    fi
}

# ── Modem command and SSH key (shared, not database-related) ──────────────────
# WWAN_CTL — remote command for the modem: reads one JSON request on stdin, prints the JSON reply.
# Uses uiwwand-ctl. When that gives no "result" and the modem has ubus, the same request goes through
# `ubus call uiwwand call`: on firmware 8.0.4.19980 uiwwand-ctl was reported to answer nothing (pull request #6).
# ubus pretty-prints its reply over several lines, so compare results with wwan_result_empty, not with a literal.
# shellcheck disable=SC2016  # expands on the modem, not here
WWAN_CTL='p=$(cat); r=$(printf "%s\n" "$p" | uiwwand-ctl 2>/dev/null); case "$r" in *\"result\"*) ;; *) if command -v ubus >/dev/null 2>&1; then u=$(ubus call uiwwand call "$p" 2>/dev/null); [ -n "$u" ] && r=$u; fi ;; esac; printf "%s\n" "$r"'

# wwan_result_empty <json> — is this {"result":{}}, the success reply of a set method?
wwan_result_empty() {
    [ "$(printf '%s' "$1" | tr -d '[:space:]')" = '{"result":{}}' ]
}

# modem_install_dropbear_key <password file> <user@ip> — call after ssh-copy-id succeeded.
# Firmware 8.x dropbear reads /etc/dropbear/authorized_keys instead of ~/.ssh/authorized_keys (pull request #6).
# Does nothing when the key already works. Needs SSH_KEY and KNOWN_HOSTS. Returns 0 when key login works.
modem_install_dropbear_key() {
    local _pf="$1" _target="$2" _t _out _err _pub _try
    _t=$(_db_tmpdir); _out="$_t/db_key_$$_$RANDOM.txt"; _err="$_t/db_keyerr_$$_$RANDOM.txt"
    _pub=$(cut -d' ' -f1,2 "$SSH_KEY.pub")
    for _try in 1 2; do
        if _db_bg 20 "$_out" "$_err" ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 \
            -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" "$_target" "exit 0"; then
            rm -f "$_out" "$_err"; return 0
        fi
        [ "$_try" -eq 2 ] && break
        _db_bg 20 "$_out" "$_err" sshpass -f "$_pf" ssh -o PubkeyAuthentication=no -o ConnectTimeout=10 \
            -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" "$_target" \
            "mkdir -p /etc/dropbear && printf '%s\n' '$_pub' >> /etc/dropbear/authorized_keys && chmod 600 /etc/dropbear/authorized_keys" || true
    done
    rm -f "$_out" "$_err"
    return 1
}

# ── Neighbour-table fallback (UNVERIFIED: works without the database) ─────────
# The U5G-Max IP is a WAN-like, changing address. When the database cannot tell us the new IP, we look in the
# gateway's ARP/neighbour table:
#   1. MODEM_MAC (config) or the MAC we learned earlier (modem_neigh.txt): the IPv4 neighbour with that MAC,
#      optionally limited to MODEM_WAN_IFACE / the learned interface, is taken as the modem.
#   2. Without a known MAC: neighbours in state REACHABLE/STALE/DELAY/PROBE (max 6, not on br*/lo) are tried with
#      key-only SSH (BatchMode, throw-away known_hosts, never a password). The first that accepts our key and has
#      uiwwand-ctl is the modem. After a modem reboot our key is gone, so this step only helps when the IP changed
#      without a reboot; set MODEM_MAC to cover the other case.
# The password is never sent to an address found this way unless it was matched by MAC.
NEIGH_FILE_DEFAULT="modem_neigh.txt"

_neigh_file() { printf '%s/%s' "${DATA_DIR:-/data/u5gmax-bandfix}" "$NEIGH_FILE_DEFAULT"; }

# neigh_remember_modem <ip> — store MAC + interface of a modem IP we just reached over SSH
neigh_remember_modem() {
    local _ip="$1" _line _dev _mac _f
    command -v ip >/dev/null 2>&1 || return 0
    _line=$(ip -4 neigh show "$_ip" 2>/dev/null | head -n 1)
    _dev=$(printf '%s' "$_line" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    _mac=$(printf '%s' "$_line" | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')
    printf '%s' "$_mac" | grep -qE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || return 0
    printf '%s' "$_dev" | grep -qE '^[A-Za-z0-9._@-]{1,32}$' || return 0
    _f=$(_neigh_file)
    if [ "$(cat "$_f" 2>/dev/null)" != "$_mac $_dev" ]; then
        printf '%s %s\n' "$_mac" "$_dev" > "$_f" 2>/dev/null || true
    fi
    return 0
}

# _neigh_ssh_is_modem <ip> — key-only SSH test against a candidate (15 s max)
_neigh_ssh_is_modem() {
    local _ip="$1" _t _out _err _kh _rc=0
    [ -n "${SSH_KEY:-}" ] && [ -f "${SSH_KEY:-}" ] && [ -n "${SSH_USER:-}" ] || return 1
    _t=$(_db_tmpdir); _out="$_t/neigh_out_$$_$RANDOM.txt"; _err="$_t/neigh_err_$$_$RANDOM.txt"
    _kh="$_t/neigh_kh_$$_$RANDOM"
    _db_bg 15 "$_out" "$_err" ssh -i "$SSH_KEY" -o BatchMode=yes -o PasswordAuthentication=no \
        -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile="$_kh" \
        "${SSH_USER}@${_ip}" "command -v uiwwand-ctl" || _rc=$?
    grep -q 'uiwwand-ctl' "$_out" 2>/dev/null || _rc=1
    rm -f "$_out" "$_err" "$_kh"
    return $_rc
}

# neigh_find_modem_ip [exclude_ip] — DB_RESULT = modem IP from the neighbour table; NEIGH_METHOD = mac|ssh
neigh_find_modem_ip() {
    local _excl="${1:-}" _mac="${MODEM_MAC:-}" _dev="${MODEM_WAN_IFACE:-}" _learned _cands _ip _n=0
    DB_RESULT=""; DB_ERROR=""; NEIGH_METHOD=""
    command -v ip >/dev/null 2>&1 || { DB_ERROR="no 'ip' command for the neighbour fallback"; return 2; }
    _learned=$(cat "$(_neigh_file)" 2>/dev/null) || _learned=""
    [ -z "$_mac" ] && _mac=$(printf '%s' "$_learned" | awk '{print $1}')
    [ -z "$_dev" ] && [ -z "${MODEM_MAC:-}" ] && _dev=$(printf '%s' "$_learned" | awk '{print $2}')
    _mac=$(printf '%s' "$_mac" | tr 'A-F' 'a-f')
    printf '%s' "$_dev" | grep -qE '^[A-Za-z0-9._@-]{1,32}$' || _dev=""

    # "ip mac state dev" for every usable IPv4 neighbour
    _cands=$(ip -4 neigh show ${_dev:+dev "$_dev"} 2>/dev/null | awk -v d="$_dev" '
        { ip=$1; mac=""; dev=d; st=$NF
          for (i=2;i<NF;i++) { if ($i=="lladdr") mac=tolower($(i+1)); if ($i=="dev") dev=$(i+1) }
          if (mac=="" || st ~ /FAILED|INCOMPLETE|NOARP|PERMANENT/) next
          print ip, mac, st, dev }')

    if [ -n "$_mac" ]; then
        _ip=$(printf '%s\n' "$_cands" | awk -v m="$_mac" '$2==m {print $1; exit}')
        if [ -n "$_ip" ] && _db_is_ipv4 "$_ip"; then
            DB_RESULT="$_ip"; NEIGH_METHOD="mac"; return 0
        fi
        DB_ERROR="modem MAC $_mac not in the neighbour table${_dev:+ on $_dev}"
        return 1
    fi

    while read -r _ip _ _ _cdev; do
        [ -n "$_ip" ] || continue
        _db_is_ipv4 "$_ip" || continue
        [ "$_ip" = "$_excl" ] && continue
        case "$_cdev" in br*|lo|docker*|veth*|tun*|wg*) continue ;; esac
        _n=$((_n + 1)); [ "$_n" -gt 6 ] && break
        if _neigh_ssh_is_modem "$_ip"; then
            DB_RESULT="$_ip"; NEIGH_METHOD="ssh"; return 0
        fi
    done <<< "$_cands"
    DB_ERROR="no neighbour accepted our SSH key (set MODEM_MAC in config to match the modem by MAC)"
    return 1
}

# ── Discovery: `u5gmax-bandfix dbinfo` ────────────────────────────────────────
# Read-only. Prints what we need to configure the PostgreSQL connection. Never prints a password.
_db_info_run() { # _db_info_run <seconds> <command...> — print stdout+stderr, truncated
    local _s="$1"; shift
    local _t _out _err _rc=0
    _t=$(_db_tmpdir); _out="$_t/dbinfo_$$_$RANDOM.txt"; _err="$_t/dbinfoerr_$$_$RANDOM.txt"
    _db_bg "$_s" "$_out" "$_err" "$@" || _rc=$?
    head -n 60 "$_out"; head -n 5 "$_err"
    rm -f "$_out" "$_err"
    [ "$_rc" -eq 137 ] && printf '    (timed out after %ss)\n' "$_s"
    return $_rc
}

_db_info_psql_port() { # _db_info_psql_port <port> <dbname|''> <sql> — via PG_OS_USER/postgres over the unix socket
    local _p="$1" _d="$2" _sql="$3" _bin _u="${PG_OS_USER:-postgres}"
    _bin=$(_db_psql_bin) || return 127
    local -a _a=(-X -A -t -q -p "$_p")
    [ -n "${PG_HOST:-}" ] && _a+=(-h "$PG_HOST")
    [ -n "$_d" ] && _a+=(-d "$_d")
    export PGCONNECT_TIMEOUT=10
    if [ "$(id -un 2>/dev/null)" = "$_u" ]; then exec "$_bin" "${_a[@]}" -c "$_sql"; fi
    _db_as_user "$_u" "$_bin" "${_a[@]}" -c "$_sql"
}

# Runs in a subshell without set -e/pipefail: many greps here legitimately find nothing.
db_info() {
    ( set +e +o pipefail; _db_info_body )
    return 0
}

_db_info_body() {
    local _p _d _dbs _bin _f
    _db_pg_defaults
    printf '== u5gmax-bandfix database info (read-only) ==\n\n'
    printf -- '-- config\n'
    printf '  DB_BACKEND=%s  MONGO=%s\n' "${DB_BACKEND:-auto}" "$(_db_mongo_target)"
    printf '  PG_HOST=%s PG_PORT=%s PG_DB=%s PG_USER=%s PG_OS_USER=%s PG_PASSWORD=%s\n' \
        "${PG_HOST:-(socket)}" "${PG_PORT:-(unset)}" "${PG_DB:-(unset)}" "${PG_USER:-(unset)}" \
        "${PG_OS_USER:-(unset)}" "$([ -n "${PG_PASSWORD:-}" ] && echo '(set)' || echo '(unset)')"
    printf '  PG_QUERY_MODEM_IP=%s\n' "${PG_QUERY_MODEM_IP:-(default)}"
    printf '  PG_QUERY_SSH_USER=%s\n' "${PG_QUERY_SSH_USER:-(default)}"
    printf '  PG_QUERY_SSH_PASS=%s\n' "${PG_QUERY_SSH_PASS:-(default)}"
    printf '  MODEM_MAC=%s MODEM_WAN_IFACE=%s learned=%s\n' "${MODEM_MAC:-(unset)}" "${MODEM_WAN_IFACE:-(unset)}" \
        "$(cat "$(_neigh_file)" 2>/dev/null || echo '(none)')"

    printf '\n-- unifi network process (db mode)\n'
    ps -eo pid,args 2>/dev/null | grep -E '[j]ava.*(unifi|ace\.jar)' | while read -r _pid _args; do
        printf '  pid %s: %s\n' "$_pid" "$(printf '%s' "$_args" | grep -oE -- '-Dunifi\.[A-Za-z.]*(db|mongo|postgres)[A-Za-z.]*=[^ ]*' | tr '\n' ' ')"
    done

    printf '\n-- database processes\n'
    ps -eo pid,user,args 2>/dev/null | grep -E '(^|/)[p]ostgres( |$)|bin/[p]ostgres|[m]ongod( |$)' | cut -c1-200 | head -n 10

    printf '\n-- listening ports (postgres / mongo / java)\n'
    if command -v ss >/dev/null 2>&1; then
        ss -ltnp 2>/dev/null | grep -Ei 'postgres|mongo|java' | head -n 20
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltnp 2>/dev/null | grep -Ei 'postgres|mongo|java' | head -n 20
    else
        printf '  (no ss or netstat)\n'
    fi

    printf '\n-- postgres unix sockets\n'
    local _sock _nsock=0
    for _sock in /run/postgresql/.s.PGSQL.* /var/run/postgresql/.s.PGSQL.* /tmp/.s.PGSQL.*; do
        [ -S "$_sock" ] || continue
        printf '  %s\n' "$_sock"; _nsock=$((_nsock + 1))
    done
    [ "$_nsock" -gt 0 ] || printf '  (none found)\n'

    printf '\n-- clients\n'
    printf '  mongo: %s\n' "$(command -v mongo || echo 'not found')"
    _bin=$(_db_psql_bin) || _bin=""
    printf '  psql:  %s\n' "${_bin:-not found (set PSQL_BIN)}"
    printf '  mongo port %s: ' "${MONGO_PORT:-27117}"
    if _db_port_open "${MONGO_HOST:-localhost}" "${MONGO_PORT:-27117}"; then echo open; else echo closed; fi

    printf '\n-- unifi properties that mention a database (values of password-like keys hidden)\n'
    for _f in /usr/lib/unifi/data/system.properties /data/unifi/data/system.properties /data/unifi/system.properties; do
        [ -f "$_f" ] || continue
        printf '  %s:\n' "$_f"
        grep -iE 'db|mongo|postgres|sql' "$_f" 2>/dev/null | grep -v '^#' \
            | sed -E 's/^([^=]*(pass|secret|token)[^=]*)=.*/\1=<hidden>/I' | sed 's/^/    /' | head -n 20
    done

    if [ -n "$_bin" ]; then
        for _p in ${PG_PORT_CANDIDATES:-5432 5434} ${PG_PORT:-}; do
            case " ${_seen_ports:-} " in *" $_p "*) continue ;; esac
            _seen_ports="${_seen_ports:-} $_p"
            printf '\n-- postgresql port %s: databases (as OS user %s)\n' "$_p" "${PG_OS_USER:-postgres}"
            _dbs=$(_db_info_run 15 _db_info_psql_port "$_p" "" \
                "SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY 1") || true
            printf '%s\n' "$_dbs" | sed 's/^/    /'
            for _d in $(printf '%s\n' "$_dbs" | grep -E '^[A-Za-z0-9_-]{1,63}$' | head -n 10); do
                [ "$_d" = "postgres" ] && continue
                printf '   tables in %s (device/setting/site first):\n' "$_d"
                _db_info_run 15 _db_info_psql_port "$_p" "$_d" \
                    "SELECT schemaname||'.'||tablename FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') ORDER BY (tablename ~* '(device|setting|site)') DESC, 1 LIMIT 40" \
                    | sed 's/^/      /' || true
                printf '   columns of tables named like device/setting in %s:\n' "$_d"
                _db_info_run 15 _db_info_psql_port "$_p" "$_d" \
                    "SELECT table_schema||'.'||table_name||': '||string_agg(column_name||' '||data_type, ', ' ORDER BY ordinal_position) FROM information_schema.columns WHERE table_name ~* '^(device|setting)s?$' GROUP BY table_schema, table_name" \
                    | sed 's/^/      /' || true
            done
        done
        unset _seen_ports
    fi

    printf '\n-- lookups with the current config\n'
    db_reset
    if db_get_modem_ip; then
        printf '  modem IP: %s (via %s)\n' "$DB_RESULT" "$DB_BACKEND_USED"
    else
        printf '  modem IP: failed — %s\n' "$DB_ERROR"
    fi
    if db_get_ssh_creds; then
        printf '  SSH credentials: user %s, password found (%s characters, not shown)\n' "$DB_SSH_USER" "${#DB_SSH_PASS}"
    else
        printf '  SSH credentials: failed — %s\n' "$DB_ERROR"
    fi
    DB_SSH_PASS=""
    if neigh_find_modem_ip ""; then
        printf '  neighbour fallback (unverified): %s (matched by %s)\n' "$DB_RESULT" "$NEIGH_METHOD"
    else
        printf '  neighbour fallback (unverified): nothing — %s\n' "$DB_ERROR"
    fi
    printf '  neighbours (ip neigh, IPv4):\n'
    ip -4 neigh show 2>/dev/null | grep -vE 'FAILED|INCOMPLETE' | head -n 15 | sed 's/^/    /'

    printf '\nIf a lookup failed: share this output (check it first) so we can find the right PG_* settings.\n'
}

# --- Cron job ---
# cron_apply — write /etc/cron.d/u5gmax-bandfix when it is missing or differs from the configured interval.
# CHECK_INTERVAL_MIN in config: minutes between checks, 1-59 (default 5); 60 or more = once an hour at :05.
# Starts at minute 2, not :00, to stay clear of the UniFi controller's own top-of-the-hour jobs.
# Returns 0 when the file was written, 1 when nothing had to change or it could not be written.
CRON_MAIN_FILE="${CRON_MAIN_FILE:-/etc/cron.d/u5gmax-bandfix}"
cron_apply() {
    local _iv="${CHECK_INTERVAL_MIN:-5}" _when _want _d=/data/u5gmax-bandfix
    printf '%s' "$_iv" | grep -qE '^[1-9][0-9]{0,3}$' || _iv=5
    if [ "$_iv" -ge 60 ]; then _when="5"; elif [ "$_iv" -eq 1 ]; then _when="*"; else _when="2-59/$_iv"; fi
    _want="# u5gmax-bandfix: ISP band enforcement for the U5G-Max. Written by the scripts; set CHECK_INTERVAL_MIN in $_d/config
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
@reboot root $_d/on-boot.sh >> $_d/band-fix.log 2>&1
$_when * * * * root $_d/band-fix.sh >> $_d/band-fix.log 2>&1"
    [ "$(cat "$CRON_MAIN_FILE" 2>/dev/null)" = "$_want" ] && return 1
    # cron ignores file names with a dot, so the temporary file never runs
    printf '%s\n' "$_want" > "$CRON_MAIN_FILE.new" 2>/dev/null || return 1
    chmod 644 "$CRON_MAIN_FILE.new" && mv "$CRON_MAIN_FILE.new" "$CRON_MAIN_FILE"
}
