#!/bin/bash
# u5gmax-bandfix: Enforce ISP band restrictions on U5G-Max from Cloud Gateway
# Band configuration and ISP profile are loaded from config (set by install.sh or CLI)

set -euo pipefail
exec </dev/null

DATA_DIR="/data/u5gmax-bandfix"
TMP_DIR="$DATA_DIR/tmp"
LOG_FILE="$DATA_DIR/band-fix.log"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
LAST_IP_FILE="$DATA_DIR/last_ip.txt"

# Max log size before rotation (bytes)
LOG_MAX_BYTES=524288  # 512 KB

# Strip non-printable characters
strip_nonprintable() {
    printf '%s' "$1" | tr -cd '[:print:]'
}

# Routine progress lines. Under cron they are held back and only written when the run logs something else, so a
# check that finds everything in order leaves one line in the log instead of eight.
STEP_LINES=""
log_step() {
    if [ -t 1 ]; then log "$@"; return; fi
    STEP_LINES="${STEP_LINES}[$(date '+%Y-%m-%d %H:%M:%S')] $(strip_nonprintable "$*")"$'\n'
}

log() {
    local msg line
    msg=$(strip_nonprintable "$*")
    line="$(printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg")"
    if [ -n "$STEP_LINES" ]; then printf '%s' "$STEP_LINES" >> "$LOG_FILE"; STEP_LINES=""; fi
    printf '%s\n' "$line" >> "$LOG_FILE"
    [ -t 1 ] && printf '%s\n' "$line" || true
}

die() {
    log "ERROR: $*"
    exit 1
}

rotate_log() {
    if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$LOG_MAX_BYTES" ]; then
        tail -n 500 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
        log "Log rotated (kept last 500 lines)"
    fi
}

validate_ip() {
    local ip="$1"
    ip=$(strip_nonprintable "$ip")
    if ! printf '%s' "$ip" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
        die "Invalid modem IP address: '$ip' — possible injection attempt"
    fi
}

validate_ssh_user() {
    local user="$1"
    if ! printf '%s' "$user" | grep -qE '^[a-zA-Z0-9_-]{1,32}$'; then
        die "Invalid SSH_USER in config: '$user' — must be 1-32 alphanumeric/underscore/dash chars"
    fi
}

# --- Shared database helper: MongoDB (older UniFi) or PostgreSQL (newer UniFi), see u5gmax-db.sh ---
# All lookups run with background+SIGKILL inside the helper: `timeout` and SSH ConnectTimeout do not work
# in UCG Fiber cron (signals are not propagated to child processes reliably).
# When the helper is missing (old install updated by an old CLI), every lookup reports "unavailable" and we
# fall back to last_ip.txt and the SSH_USER/SSH_PASS cached in config.
if [ -f "$DATA_DIR/u5gmax-db.sh" ]; then
    # shellcheck source=u5gmax-db.sh
    . "$DATA_DIR/u5gmax-db.sh"
else
    db_get_modem_ip()      { DB_ERROR="u5gmax-db.sh missing in $DATA_DIR (run 'u5gmax-bandfix update')"; DB_BACKEND_USED=none; return 2; }
    db_get_ssh_creds()     { db_get_modem_ip; }
    neigh_find_modem_ip()  { DB_ERROR="u5gmax-db.sh missing"; return 2; }
    modem_install_dropbear_key() { return 0; }
    cron_apply() { return 1; }
    wwan_result_empty() { printf '%s' "$1" | grep -q '"result":{}'; }
    WWAN_CTL="uiwwand-ctl"
    neigh_remember_modem() { return 0; }
    DB_RESULT=""; DB_ERROR=""; DB_BACKEND_USED=""; DB_SSH_USER=""; DB_SSH_PASS=""; NEIGH_METHOD=""
fi

# --- Helper: run SSH with guaranteed termination via background+SIGKILL (20s max) ---
# Usage: _ssh_bg <outfile> [ssh args...] (stdin from caller via redirect)
# Output captured to outfile; returns ssh exit code.
#
# IMPORTANT: bash redirects background process stdin to /dev/null when job
# control is disabled (cron, non-interactive). We save the caller's stdin to a
# tempfile BEFORE backgrounding, then pass it explicitly so ssh/uiwwand-ctl
# gets the JSON payload.
_ssh_bg() {
    local _out="$1"; shift
    local _rc=0 _in="$TMP_DIR/ssh_bg_stdin_$$"
    cat > "$_in"        # drain caller's stdin NOW (foreground — inherits caller's redirect)
    : > "$_out"
    ssh "$@" < "$_in" > "$_out" 2>/dev/null &
    local _pid=$!
    ( sleep 20 && kill -9 "$_pid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null; wait "$_kpid" 2>/dev/null || true
    rm -f "$_in"
    return $_rc
}

# --- Helper: read the modem's radio preferences (live form first) ---
# get-radio-pref has two forms:
#   {"method":"get-radio-pref"}                       the modem's LIVE selection preference
#   {"method":"get-radio-pref","params":{"iccid":X}}  a stored per-SIM profile (can look
#       compliant after a reboot or a controller config push has reset the live preference)
# Compliance must be judged on the live preference, so ask the parameter-less form first
# and only fall back to the iccid form when that gives no usable answer (older firmware).
# Both forms were seen to return lte_band / nr5g_sa_band / nr5g_nsa_band / mode (live form
# checked on firmware 8.0.4; the difference between the forms was reported on 7.5.3).
# Usage: _get_radio_pref <outfile> <tag>   (JSON reply in outfile; returns the ssh rc)
_get_radio_pref() {
    local _out="$1" _tag="$2" _rc=0 _req
    _req="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-${_tag}.json"
    printf '{"method":"get-radio-pref"}\n' > "$_req"
    _ssh_bg "$_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_req" || _rc=$?
    if [ "$_rc" -ne 0 ] || [ ! -s "$_out" ] || ! grep -q '"mode"' "$_out"; then
        log "Parameter-less get-radio-pref gave no usable answer - falling back to the iccid form"
        _rc=0
        printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}\n' "$ICCID" > "$_req"
        _ssh_bg "$_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_req" || _rc=$?
    fi
    rm -f "$_req"
    return "$_rc"
}

# --- Helper: update known_hosts when IP changes ---
# ssh-keyscan uses SIGALRM internally for its -T timeout, which does not
# fire reliably in the UCG Fiber cron container namespace — wrap it in the
# same background+SIGKILL pattern used for the database queries and ssh.
_update_known_hosts() {
    local _old="$1" _new="$2" _rc=0
    log "IP changed ($_old → $_new) — updating known_hosts..."
    if [ -f "$KNOWN_HOSTS" ] && [ -n "$_old" ]; then
        ssh-keygen -R "$_old" -f "$KNOWN_HOSTS" 2>/dev/null || true
    fi
    : > "$TMP_DIR/known_hosts.tmp"
    ssh-keyscan -T 10 "$_new" > "$TMP_DIR/known_hosts.tmp" 2>/dev/null &
    local _kspid=$!
    ( sleep 15 && kill -9 "$_kspid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kkpid=$!
    { wait "$_kspid" 2>/dev/null; } || _rc=$?
    kill "$_kkpid" 2>/dev/null; wait "$_kkpid" 2>/dev/null || true
    if [ $_rc -ne 0 ] || [ ! -s "$TMP_DIR/known_hosts.tmp" ]; then
        rm -f "$TMP_DIR/known_hosts.tmp"
        die "Could not scan SSH host key for $_new (timeout or no keys returned)"
    fi
    mv "$TMP_DIR/known_hosts.tmp" "$KNOWN_HOSTS"
    printf '%s\n' "$_new" > "$LAST_IP_FILE"
}

# --- Helper: follow credential changes in UniFi (the device SSH user/password can be rotated) ---
# The config caches SSH_USER/SSH_PASS from install time. When UniFi changes them (new adoption, firmware, rotation) the cached pair
# is stale and every key reinstall fails ("ssh-copy-id failed rc=5") although the modem is online. Re-read them from the UniFi
# database and, when they differ, rewrite the config (values single-quoted, so any password survives `. config`).
_refresh_credentials() {
    local _u _p _cu _cp
    if ! db_get_ssh_creds; then
        log "Could not read the current SSH credentials from UniFi ($DB_ERROR) — keeping the cached ones"
        return 0
    fi
    _u="$DB_SSH_USER"; _p="$DB_SSH_PASS"; DB_SSH_PASS=""
    _cu="$SSH_USER"; _cp=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_PASS:-}")
    [ "$_u" = "$_cu" ] && [ "$_p" = "$_cp" ] && return 0
    log "UniFi's SSH credentials changed (user: $_cu -> $_u${_p:+, password updated}) — updating the config"
    local _tmp="$CONFIG.new"
    grep -vE '^(SSH_USER|SSH_PASS)=' "$CONFIG" > "$_tmp" 2>/dev/null || : > "$_tmp"
    printf 'SSH_USER=%s\n' "'$_u'" >> "$_tmp"
    printf "SSH_PASS='%s'\n" "$(printf '%s' "$_p" | sed "s/'/'\\\\''/g")" >> "$_tmp"
    chmod 600 "$_tmp"; mv "$_tmp" "$CONFIG"
    SSH_USER="$_u"
}

# --- Helper: reinstall SSH key using controller credentials (self-heal after modem reboot) ---
# Modem tmpfs is wiped on reboot: authorized_keys + host keys are lost.
# This reads the controller SSH password (config cache, else UniFi database), rescans the host key,
# and runs ssh-copy-id — same as install.sh does on first install.
_reinstall_key() {
    local _ip="$1" _rc=0
    log "Attempting SSH key reinstall via controller credentials..."

    if ! command -v sshpass >/dev/null 2>&1; then
        log "sshpass not available — cannot self-heal (re-run install.sh)"
        return 1
    fi

    # Try cached password from config first (written by install.sh, no database needed)
    local _pass=""
    if [ -f "$CONFIG" ]; then
        _pass=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_PASS:-}")
    fi

    # Fall back to the UniFi database if the cache is missing or empty
    if [ -z "$_pass" ] || [ "$_pass" = "null" ]; then
        log "No cached SSH password in config — asking the UniFi database..."
        local _attempt _drc
        for _attempt in 1 2; do
            _drc=0; db_get_ssh_creds || _drc=$?
            if [ "$_drc" -eq 0 ]; then _pass="$DB_SSH_PASS"; DB_SSH_PASS=""; break; fi
            log "Database password lookup failed: $DB_ERROR"
            [ "$_drc" -eq 2 ] && break                 # database unavailable: retrying will not help
            [ "$_attempt" -eq 1 ] && log "Retrying in 10s..." && sleep 10
        done
    fi

    if [ -z "$_pass" ] || [ "$_pass" = "null" ]; then
        log "Could not retrieve controller SSH password (no SSH_PASS in config, database lookup failed) — cannot self-heal (re-run install.sh)"
        return 1
    fi

    log "Rescanning host key for $_ip (modem reboot regenerates host keys on tmpfs)..."
    : > "$TMP_DIR/reinstall_kh.tmp"
    ssh-keyscan -T 10 "$_ip" > "$TMP_DIR/reinstall_kh.tmp" 2>/dev/null &
    local _kspid=$!
    ( sleep 15 && kill -9 "$_kspid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kkpid=$!
    { wait "$_kspid" 2>/dev/null; } || true
    kill "$_kkpid" 2>/dev/null; wait "$_kkpid" 2>/dev/null || true

    if [ ! -s "$TMP_DIR/reinstall_kh.tmp" ]; then
        rm -f "$TMP_DIR/reinstall_kh.tmp"
        log "Host key scan failed — modem unreachable at $_ip"
        return 1
    fi
    mv "$TMP_DIR/reinstall_kh.tmp" "$KNOWN_HOSTS"
    log "Host key updated"

    local _pf="$TMP_DIR/reinstall_pf_$$"
    printf '%s' "$_pass" > "$_pf"
    chmod 600 "$_pf"

    _rc=0
    sshpass -f "$_pf" ssh-copy-id \
        -i "${SSH_KEY}.pub" \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="$KNOWN_HOSTS" \
        -o ConnectTimeout=10 \
        "${SSH_USER}@${_ip}" < /dev/null > /dev/null 2>/dev/null &
    local _scpid=$!
    ( sleep 30 && kill -9 "$_scpid" 2>/dev/null ) >/dev/null 2>&1 &
    local _sckpid=$!
    { wait "$_scpid" 2>/dev/null; } || _rc=$?
    kill "$_sckpid" 2>/dev/null; wait "$_sckpid" 2>/dev/null || true

    if [ $_rc -ne 0 ]; then
        rm -f "$_pf"
        log "ssh-copy-id failed (rc=$_rc) — wrong password or sshd configuration changed"
        return 1
    fi

    if ! modem_install_dropbear_key "$_pf" "${SSH_USER}@${_ip}"; then
        log "WARNING: key copied, but key login on $_ip still fails"
    fi
    rm -f "$_pf"

    log "SSH key reinstalled on $_ip"
    # The modem has rebooted: an earlier failed attempt says nothing about it now
    rm -f "$FIX_STAMP" "$WCDMA_STAMP"
    return 0
}

# --- Log rotation ---
rotate_log

# --- Create temp directory ---
mkdir -p "$TMP_DIR"
chmod 700 "$TMP_DIR"

# --- Singleton guard (atomic via mkdir) ---
LOCK_DIR="$DATA_DIR/.lock"
# A run takes minutes at most: an older lock was left behind by a power cut or kill, and would block every later run
if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +20 2>/dev/null)" ]; then
    log "Removing stale lock"
    rmdir "$LOCK_DIR" 2>/dev/null || true
fi
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    log "Another instance is running — exiting"
    exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null; rm -f "$TMP_DIR"/u5gmax-bandfix-* "$TMP_DIR"/mongo_ip.txt "$TMP_DIR"/db_* "$TMP_DIR"/neigh_* "$TMP_DIR"/dbinfo* "$TMP_DIR"/ssh_*.txt "$TMP_DIR"/ssh_bg_stdin_* "$TMP_DIR"/known_hosts.tmp "$TMP_DIR"/reinstall_*' EXIT

# --- Load config ---
[ -f "$CONFIG" ] || die "Config not found: $CONFIG (run install.sh first)"
# shellcheck source=/dev/null
source "$CONFIG"
: "${SSH_USER:?CONFIG missing SSH_USER}"
validate_ssh_user "$SSH_USER"

# Keep the cron job in line with CHECK_INTERVAL_MIN (also moves older hourly installs to the current default)
if cron_apply; then log "Cron schedule updated (check every ${CHECK_INTERVAL_MIN:-5} min)"; fi

# Frequent checks must not mean frequent radio resets: when a fix did not work, cron tries again after an hour.
# A run by hand always tries.
FIX_STAMP="$DATA_DIR/.fix_failed"
WCDMA_STAMP="$DATA_DIR/.wcdma_reset"
_recent() { [ ! -t 1 ] && [ -n "$(find "$1" -maxdepth 0 -mmin -55 2>/dev/null)" ]; }

# ISP profile — PROFILE is authoritative. Band lists for the *built-in* profiles
# are always derived here, never trusted from a persisted config value, so a
# version update propagates new band specs without requiring a manual "switch
# profile" round-trip. The "custom" profile is the one exception: by
# definition its band lists only exist in config (the user chose them), so
# they're read from config and strictly validated before use.
validate_band_list() {
    local label="$1" value="$2"
    printf '%s' "$value" | grep -qE '^[0-9]{1,3}(,[0-9]{1,3})*$' || \
        die "Invalid $label in config: '$value' — expected comma-separated band numbers, each 1-3 digits"
}

: "${PROFILE:=odido}"
case "$PROFILE" in
    freemobile)
        PROFILE_NAME="Free Mobile FR"
        MODEM_MODEL="UMBBE631"
        LTE_REQUIRED="1,3,7,8,20,28"
        NR5G_SA_REQUIRED="1,28,78"
        NR5G_NSA_REQUIRED="1,28,78"
        ;;
    custom)
        PROFILE_NAME="Custom"
        MODEM_MODEL="${MODEM_MODEL:-auto-detected}"
        : "${LTE_REQUIRED:?CONFIG missing LTE_REQUIRED for custom profile}"
        : "${NR5G_SA_REQUIRED:?CONFIG missing NR5G_SA_REQUIRED for custom profile}"
        : "${NR5G_NSA_REQUIRED:?CONFIG missing NR5G_NSA_REQUIRED for custom profile}"
        validate_band_list "LTE_REQUIRED" "$LTE_REQUIRED"
        validate_band_list "NR5G_SA_REQUIRED" "$NR5G_SA_REQUIRED"
        validate_band_list "NR5G_NSA_REQUIRED" "$NR5G_NSA_REQUIRED"
        ;;
    *)
        PROFILE="odido"
        PROFILE_NAME="Odido NL"
        MODEM_MODEL="UMBBE630"
        LTE_REQUIRED="1,3,7,32,38"
        NR5G_SA_REQUIRED="1,3,7,38,78"
        NR5G_NSA_REQUIRED="1,3,7,38,78"
        ;;
esac

# --- Get current U5G-Max IP (cache-first: skip the database on normal cron runs) ---
LAST_IP=""
[ -f "$LAST_IP_FILE" ] && LAST_IP=$(tr -d '\r\n' < "$LAST_IP_FILE")

U5G_IP=""
if printf '%s' "$LAST_IP" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' 2>/dev/null; then
    U5G_IP="$LAST_IP"
    log_step "U5G-Max IP (cached): $U5G_IP"
else
    log "No cached IP — asking the UniFi database..."
    _drc=0; db_get_modem_ip || _drc=$?
    if [ "$_drc" -eq 0 ]; then
        U5G_IP="$DB_RESULT"
        log "Database ($DB_BACKEND_USED) result: '$U5G_IP'"
    else
        _dberr="$DB_ERROR"
        log "Database lookup failed: $_dberr"
        _nrc=0; neigh_find_modem_ip "" || _nrc=$?
        if [ "$_nrc" -eq 0 ]; then
            U5G_IP="$DB_RESULT"
            log "U5G-Max IP from the neighbour table (unverified fallback, matched by $NEIGH_METHOD): $U5G_IP"
        elif [ "$_drc" -eq 1 ]; then
            die "U5G-Max (UMBBE*) not found in the UniFi database — is the modem adopted?"
        else
            die "Database unavailable and no cached IP in $LAST_IP_FILE ($_dberr) — run 'u5gmax-bandfix dbinfo', set MODEM_MAC in config, or write the modem IP to $LAST_IP_FILE"
        fi
    fi
    validate_ip "$U5G_IP"
    _update_known_hosts "" "$U5G_IP"
fi

SSH_OPTS="-i $SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN_HOSTS"

# --- SSH connectivity check (if cached IP fails: ask the database / neighbour table for a new IP, then self-heal key) ---
# Report an SSH failure honestly: when we could not look up a current modem IP (database unavailable and the
# neighbour fallback found nothing), the modem may just as well be online at a new address. Do not call that "offline".
_report_ssh_failure() {
    if [ "$_ip_checked" = 1 ]; then
        log "WARNING: SSH to U5G-Max failed${1:+ $1} — device offline or unreachable"
    else
        log "WARNING: database unavailable and SSH to U5G-Max at $U5G_IP failed${1:+ $1} — the modem may be offline or have a new IP we cannot look up ($_dberr). Run 'u5gmax-bandfix dbinfo', set MODEM_MAC in config, or write the current IP to $LAST_IP_FILE"
    fi
}

log_step "Checking SSH connectivity..."
_chk="$TMP_DIR/ssh_chk.txt"
if ! _ssh_bg "$_chk" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "exit 0"; then
    log "SSH failed at $U5G_IP — asking the UniFi database for an updated IP (up to 5 attempts)..."
    _fresh="" _poll=1 _dberr="" _ip_checked=0
    while [ "$_poll" -le 5 ]; do
        _drc=0; db_get_modem_ip || _drc=$?
        if [ "$_drc" -eq 0 ]; then
            _fresh="$DB_RESULT"
            break
        fi
        _dberr="$DB_ERROR"
        if [ "$_drc" -eq 2 ]; then
            log "Database unavailable: $_dberr — not retrying"
            break
        fi
        log "Database IP lookup failed (attempt $_poll/5): $_dberr — retrying in 15s..."
        sleep 15
        _poll=$((_poll + 1))
    done
    if [ -n "$_fresh" ]; then
        _ip_checked=1
        if [ "$_fresh" != "$U5G_IP" ]; then
            _update_known_hosts "$U5G_IP" "$_fresh"
            U5G_IP="$_fresh"
        fi
    else
        # Database could not tell us: try the gateway's neighbour table (unverified fallback, see u5gmax-db.sh)
        _nrc=0; neigh_find_modem_ip "$U5G_IP" || _nrc=$?
        if [ "$_nrc" -eq 0 ]; then
            _ip_checked=1
            if [ "$DB_RESULT" != "$U5G_IP" ]; then
                _fresh="$DB_RESULT"
                log "Neighbour table suggests the modem is now at $_fresh (unverified fallback, matched by $NEIGH_METHOD)"
                if ( _update_known_hosts "$U5G_IP" "$_fresh" ); then
                    U5G_IP="$_fresh"
                else
                    log "WARNING: Could not scan host key for $_fresh — keeping $U5G_IP"
                    _ip_checked=0
                fi
            fi
        else
            log "Neighbour-table fallback found nothing: $DB_ERROR"
        fi
    fi
    _refresh_credentials
    if ! _ssh_bg "$_chk" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "exit 0"; then
        if _reinstall_key "$U5G_IP"; then
            if ! _ssh_bg "$_chk" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "exit 0"; then
                _report_ssh_failure "even after key reinstall"
                exit 0
            fi
        else
            _report_ssh_failure ""
            exit 0
        fi
    fi
else
    # SSH to cached IP succeeded — check if the database has a newer IP and switch immediately
    if [ -n "$LAST_IP" ]; then
        _drc=0; db_get_modem_ip || _drc=$?
        if [ "$_drc" -eq 0 ] && [ "$DB_RESULT" != "$U5G_IP" ]; then
            _db_ip="$DB_RESULT"
            log "INFO: IP changed ($U5G_IP → $_db_ip) — switching to new IP now"
            if ( _update_known_hosts "$U5G_IP" "$_db_ip" ); then
                U5G_IP="$_db_ip"
                log "INFO: Now using $U5G_IP for remainder of this run"
            else
                log "WARNING: Could not scan host key for $_db_ip — continuing with $U5G_IP (still reachable)"
            fi
        elif [ "$_drc" -ne 0 ]; then
            log "INFO: database lookup skipped ($DB_ERROR) — cached IP $U5G_IP works over SSH"
        fi
    fi
fi
# Remember the modem's MAC/interface so the neighbour fallback can find it after an IP change
neigh_remember_modem "$U5G_IP" || true

# --- Fetch ICCID live from modem (not from static config — survives SIM swaps) ---
log_step "Reading ICCID from modem..."
_tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-sim.json"
_ssh_out="$TMP_DIR/ssh_sim.txt"
printf '%s\n' '{"method":"get-sim-state"}' > "$_tmpfile"
_ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || true
_sim_out=$(cat "$_ssh_out")
rm -f "$_tmpfile" "$_ssh_out"
ICCID=$(printf '%s' "$_sim_out" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || true

if [ -z "$ICCID" ]; then
    [ -n "${ICCID_CACHE:-}" ] && ICCID="$ICCID_CACHE" || \
        die "Could not read ICCID from modem and no cache available"
    log "WARNING: Using cached ICCID (modem may still be initializing)"
fi

ICCID=$(strip_nonprintable "$ICCID")
if ! printf '%s' "$ICCID" | grep -qE '^[0-9]{18,20}$'; then
    die "Invalid ICCID: '$ICCID'"
fi
log_step "ICCID: $ICCID"

if [ "${ICCID_CACHE:-}" != "$ICCID" ]; then
    if grep -q "^ICCID_CACHE=" "$CONFIG" 2>/dev/null; then
        sed -i "s/^ICCID_CACHE=.*/ICCID_CACHE=\"$ICCID\"/" "$CONFIG"
    else
        printf 'ICCID_CACHE="%s"\n' "$ICCID" >> "$CONFIG"
    fi
fi

# --- Fetch current band configuration ---
log_step "Fetching current band config..."
_ssh_out="$TMP_DIR/ssh_get.txt"
_get_radio_pref "$_ssh_out" "get" || \
    { rm -f "$_ssh_out"; die "get-radio-pref failed"; }
CURRENT=$(tr -d '\r\n\t' < "$_ssh_out")
rm -f "$_ssh_out"

if [ -z "$CURRENT" ]; then
    log "WARNING: uiwwand-ctl returned empty response — modem still initializing, cron will retry"
    exit 0
fi
log_step "Current: $CURRENT"

# --- Fetch current RAT mode ---
_tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-rat-st.json"
_ssh_out="$TMP_DIR/ssh_rat_st.txt"
printf '%s\n' '{"method":"get-radio-status"}' > "$_tmpfile"
_ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || true
RAT_STATUS=$(cat "$_ssh_out")
rm -f "$_tmpfile" "$_ssh_out"
RAT_MODE=$(printf '%s' "$RAT_STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('result',{}).get('rat-mode-active',''))" 2>/dev/null) || true
RAT_MODE=$(strip_nonprintable "$RAT_MODE")

if [ "$RAT_MODE" = "WCDMA" ]; then
    if _recent "$WCDMA_STAMP"; then
        log "WARNING: WCDMA - modem still on 3G after a reset less than an hour ago, waiting before trying again"
        exit 0
    fi
    : > "$WCDMA_STAMP"
    log "WARNING: WCDMA detected — modem stuck on 3G, forcing reregistration to 4G/5G"
    _tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-rat.json"
    _ssh_out="$TMP_DIR/ssh_rat_set.txt"
    printf '%s\n' '{"method":"set-radio-pref","params":{"iccid":"'"$ICCID"'","mode":"5gnr,lte"}}' > "$_tmpfile"
    _ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || true
    RESULT=$(cat "$_ssh_out")
    rm -f "$_tmpfile" "$_ssh_out"
    if wwan_result_empty "$RESULT"; then
        log "SUCCESS: RAT mode reconfiguration triggered"
    else
        log "WARNING: RAT mode reconfiguration attempted but unexpected response: $RESULT"
    fi
    log "Waiting 60s for modem to reregister..."
    sleep 60
    _tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-rat-st2.json"
    _ssh_out="$TMP_DIR/ssh_rat_st2.txt"
    printf '%s\n' '{"method":"get-radio-status"}' > "$_tmpfile"
    _ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || true
    RAT_STATUS=$(cat "$_ssh_out")
    rm -f "$_tmpfile" "$_ssh_out"
    RAT_MODE=$(printf '%s' "$RAT_STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('result',{}).get('rat-mode-active',''))" 2>/dev/null) || true
    RAT_MODE=$(strip_nonprintable "$RAT_MODE")
    if [ "$RAT_MODE" = "WCDMA" ]; then
        log "WCDMA persists after reregistration — modem may need manual intervention, skipping band fix this run"
        exit 0
    fi
    _ssh_out="$TMP_DIR/ssh_get2.txt"
    _get_radio_pref "$_ssh_out" "get2" || \
        { rm -f "$_ssh_out"; die "get-radio-pref failed"; }
    CURRENT=$(tr -d '\r\n\t' < "$_ssh_out")
    rm -f "$_ssh_out"
    if [ -z "$CURRENT" ]; then
        log "WARNING: uiwwand-ctl returned empty after WCDMA recovery — modem still initializing, cron will retry"
        exit 0
    fi
    log "Current: $CURRENT"
fi

# --- Check compliance: compare against ISP profile spec ---
check_compliance() {
    local json="$1"
    python3 - "$json" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED" << 'PYEOF'
import json, sys

def parse_bands(s):
    return {int(b.strip()) for b in s.split(",") if b.strip().isdigit()}

try:
    current = json.loads(sys.argv[1])
    result = current.get("result", {})
    required = {
        "lte_band":      parse_bands(sys.argv[2]),
        "nr5g_sa_band":  parse_bands(sys.argv[3]),
        "nr5g_nsa_band": parse_bands(sys.argv[4]),
    }
    mismatches = []
    # Check mode — must be exactly "5gnr,lte"
    actual_mode = result.get("mode", "")
    if actual_mode != "5gnr,lte":
        mismatches.append(f"  mode: is '{actual_mode}', must be '5gnr,lte'")
    for key, req_bands in required.items():
        actual_str = result.get(key, "")
        actual_bands = parse_bands(actual_str) if actual_str else set()
        if actual_bands != req_bands:
            extra   = sorted(actual_bands - req_bands)
            missing = sorted(req_bands - actual_bands)
            parts = []
            if extra:   parts.append(f"extra={extra}")
            if missing: parts.append(f"missing={missing}")
            mismatches.append(f"  {key}: {', '.join(parts)}")
    if mismatches:
        for m in mismatches:
            print(m)
    sys.exit(0)
except Exception as e:
    print(f"Parse error: {e} — raw input: {sys.argv[1][:200]}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

MISMATCHES=$(check_compliance "$CURRENT")
if [ -z "$MISMATCHES" ]; then
    STEP_LINES=""
    rm -f "$FIX_STAMP"
    log "OK: Band configuration matches ${PROFILE_NAME} spec — nothing to do"
    exit 0
fi

if _recent "$FIX_STAMP"; then
    log "ERROR: Bands are still wrong after a failed fix less than an hour ago, waiting before trying again"
    exit 1
fi

log "Non-compliant configuration detected:"
while IFS= read -r line; do
    log "$line"
done <<< "$MISMATCHES"

# --- Apply band fix ---
log "Applying ${PROFILE_NAME}-spec band configuration..."
: > "$FIX_STAMP"   # removed again when the bands are verified

PAYLOAD=$(printf \
    '{"method":"set-radio-pref","params":{"iccid":"%s","mode":"5gnr,lte","lte_band":"%s","nr5g_sa_band":"%s","nr5g_nsa_band":"%s"}}' \
    "$ICCID" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED")

_tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N).json"
_ssh_out="$TMP_DIR/ssh_set.txt"
printf '%s\n' "$PAYLOAD" > "$_tmpfile"
_ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || \
    { rm -f "$_tmpfile" "$_ssh_out"; die "set-radio-pref command failed"; }
RESULT=$(cat "$_ssh_out")
rm -f "$_tmpfile" "$_ssh_out"

if wwan_result_empty "$RESULT"; then
    log "SUCCESS: Band configuration applied"
else
    die "Unexpected response from set-radio-pref: $RESULT"
fi

# --- Verify ---
# The modem accepts set-radio-pref at once but can apply it later: on a UCG Fiber the live preference was still
# the old one a second after "SUCCESS". Poll for up to a minute; a failed read (radio re-registering) is not fatal.
log "Verifying (the modem can take up to a minute to switch bands)..."
_ssh_out="$TMP_DIR/ssh_verify.txt"
REMAINING="  no answer from the modem"
_vstart=$(date +%s)
while :; do
    sleep 3
    VERIFY=""
    if _get_radio_pref "$_ssh_out" "verify"; then VERIFY=$(tr -d '\r\n\t' < "$_ssh_out"); fi
    if printf '%s' "$VERIFY" | grep -q '"mode"'; then
        REMAINING=$(check_compliance "$VERIFY") || REMAINING="  unreadable answer from the modem"
        [ -z "$REMAINING" ] && break
    fi
    [ $(( $(date +%s) - _vstart )) -ge 60 ] && break
done
rm -f "$_ssh_out"
if [ -n "$REMAINING" ]; then
    # Tell "not stored" apart from "stored, but not active": ask for the stored per-SIM profile
    _tmpfile="$TMP_DIR/u5gmax-bandfix-$(date +%s%N)-stored.json"
    printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}\n' "$ICCID" > "$_tmpfile"
    _ssh_bg "$_ssh_out" $SSH_OPTS "${SSH_USER}@${U5G_IP}" "$WWAN_CTL" < "$_tmpfile" || true
    _stored=$(tr -d '\r\n\t' < "$_ssh_out"); rm -f "$_tmpfile" "$_ssh_out"
    if [ -n "$_stored" ] && _sm=$(check_compliance "$_stored") && [ -z "$_sm" ]; then
        log "The modem stored the ${PROFILE_NAME} bands for this SIM, but still uses other bands after 60s"
    else
        log "Stored profile for this SIM: ${_stored:-no answer}"
    fi
    die "Fix applied but config still non-compliant:$REMAINING"
fi

rm -f "$FIX_STAMP"
log "VERIFIED: ${PROFILE_NAME}-compliant band configuration confirmed"
log "Done."
