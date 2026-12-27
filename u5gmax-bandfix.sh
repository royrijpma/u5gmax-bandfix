#!/bin/bash
# u5gmax-bandfix — interactive CLI for managing ISP band restrictions on U5G-Max
# Installed to /usr/local/sbin/u5gmax-bandfix

set -euo pipefail

VERSION="1.7.0"
DATA_DIR="/data/u5gmax-bandfix"
CONFIG="$DATA_DIR/config"
SSH_KEY="$DATA_DIR/id_ed25519"
KNOWN_HOSTS="$DATA_DIR/known_hosts"
LOG_FILE="$DATA_DIR/band-fix.log"
CRON_FILE="/etc/cron.d/u5gmax-bandfix"
BAND_FIX="$DATA_DIR/band-fix.sh"
REBOOT_CRON_FILE="/etc/cron.d/u5gmax-reboot"
# shellcheck disable=SC2034  # TMP_DIR is used by the sourced u5gmax-db.sh
TMP_DIR="$DATA_DIR/tmp"
DB_HELPER="$DATA_DIR/u5gmax-db.sh"
DB_HELPER_URL="https://raw.githubusercontent.com/royrijpma/u5gmax-bandfix/main/u5gmax-db.sh"

# Colors
R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'
B='\033[0;34m'; C='\033[0;36m'; W='\033[1;37m'; NC='\033[0m'
BOLD='\033[1m'

# ── Helpers ───────────────────────────────────────────────────────────────────
die()  { printf "${R}✗ ERROR: %s${NC}\n" "$*" >&2; exit 1; }
pause() { printf "\nPress Enter to continue..."; read -r; }

# --- Common LTE / NR5G bands, for custom band selection ---
# "code:description" — covers the bands most FWA/CPE modems and carriers use
# worldwide. Not an exhaustive 3GPP list (mmWave bands omitted) — if a band
# you need isn't listed, use the "enter manually" option.
LTE_BAND_LIST=(
    "1:2100 MHz"            "2:1900 MHz (US PCS)"     "3:1800 MHz"
    "4:1700/2100 MHz (US/CA AWS)" "5:850 MHz"          "7:2600 MHz"
    "8:900 MHz"              "12:700 MHz (US)"        "13:700 MHz (US)"
    "14:700 MHz (US, public safety)" "20:800 MHz (EU digital dividend)"
    "25:1900 MHz (US)"       "26:850 MHz (US)"        "28:700 MHz (APT)"
    "29:700 MHz (US, SDL)"   "32:1500 MHz (SDL)"      "38:2600 MHz (TDD)"
    "40:2300 MHz (TDD)"      "41:2500 MHz (TDD)"      "42:3500 MHz (TDD)"
    "66:1700/2100 MHz (AWS-3)" "71:600 MHz (US)"
)
NR_BAND_LIST=(
    "1:2100 MHz"            "2:1900 MHz (US)"         "3:1800 MHz"
    "5:850 MHz"              "7:2600 MHz"              "8:900 MHz"
    "12:700 MHz (US)"        "20:800 MHz (EU)"         "25:1900 MHz (US)"
    "28:700 MHz (APT)"       "38:2600 MHz (TDD)"       "40:2300 MHz (TDD)"
    "41:2500 MHz (TDD)"      "48:3600 MHz (CBRS, US)"  "66:1700/2100 MHz (AWS-3)"
    "71:600 MHz (US)"        "77:3300-4200 MHz (C-band, TDD)"
    "78:3300-3800 MHz (C-band, TDD — most common global mid-band 5G)"
    "79:4400-5000 MHz (TDD)"
)

# select_bands <title> <preselected_csv> <"code:desc" entry> ...
# Interactive checklist. Prints the chosen comma-separated band list to stdout
# (all UI goes to stderr so it's safe to capture with $(...)).
select_bands() {
    local title="$1" preselect="$2"; shift 2
    local -a entries=("$@")
    local -a codes=() descs=() selected=()
    local i entry code desc
    local _sel_input _manual _tok _t _idx

    for entry in "${entries[@]}"; do
        code="${entry%%:*}"; desc="${entry#*:}"
        codes+=("$code"); descs+=("$desc")
        if printf ',%s,' "$preselect" | grep -q ",$code,"; then
            selected+=(1)
        else
            selected+=(0)
        fi
    done

    while true; do
        printf "\n${BOLD}%s${NC}\n" "$title" >&2
        for i in "${!codes[@]}"; do
            if [ "${selected[$i]}" = "1" ]; then
                printf "  %2d) ${G}[x]${NC} %-4s %s\n" "$((i+1))" "${codes[$i]}" "${descs[$i]}" >&2
            else
                printf "  %2d) [ ] %-4s %s\n" "$((i+1))" "${codes[$i]}" "${descs[$i]}" >&2
            fi
        done
        printf "\n  Enter numbers to toggle (e.g. 1 3 7), 'a'=all, 'n'=none,\n" >&2
        printf "  'm'=enter band numbers manually, 'd'=done: " >&2
        read -r _sel_input

        case "$_sel_input" in
            d|D|"")
                break
                ;;
            a|A)
                for i in "${!selected[@]}"; do selected[$i]=1; done
                ;;
            n|N)
                for i in "${!selected[@]}"; do selected[$i]=0; done
                ;;
            m|M)
                read -r -p "  Enter band numbers, comma-separated (e.g. 1,3,7,20): " _manual >&2
                _manual=$(printf '%s' "$_manual" | tr -d '[:space:]')
                if ! printf '%s' "$_manual" | grep -qE '^[0-9]{1,3}(,[0-9]{1,3})*$'; then
                    printf "  ${R}Invalid format — expected comma-separated band numbers, each 1-3 digits (e.g. 1,3,7,20). Did the commas get dropped?${NC}\n" >&2
                    continue
                fi
                printf '%s\n' "$_manual"
                return 0
                ;;
            *)
                for _tok in $_sel_input; do
                    _tok="${_tok//,/ }"
                    for _t in $_tok; do
                        if [[ "$_t" =~ ^[0-9]+$ ]] && [ "$_t" -ge 1 ] 2>/dev/null && [ "$_t" -le "${#codes[@]}" ] 2>/dev/null; then
                            _idx=$((_t - 1))
                            if [ "${selected[$_idx]}" = "1" ]; then selected[$_idx]=0; else selected[$_idx]=1; fi
                        fi
                    done
                done
                ;;
        esac
    done

    local out=""
    for i in "${!codes[@]}"; do
        [ "${selected[$i]}" = "1" ] && out="${out}${codes[$i]},"
    done
    printf '%s\n' "${out%,}"
}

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

_resolve_band_profile() {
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
}

# Load config early so MODEM_MODEL and profile vars are available globally
# shellcheck source=/dev/null
[ -f "$CONFIG" ] && source "$CONFIG" || true
_resolve_band_profile

# ── Database helper (MongoDB on older UniFi, PostgreSQL on newer; see u5gmax-db.sh) ──
# An old CLI's "update" does not know this file yet: fetch it once when it is missing.
if [ ! -f "$DB_HELPER" ] && [ -d "$DATA_DIR" ] && [ "$(id -u)" -eq 0 ] && command -v curl >/dev/null 2>&1; then
    if curl -sSL --max-time 20 "$DB_HELPER_URL" -o "$DB_HELPER.new" 2>/dev/null && grep -q 'db_get_modem_ip' "$DB_HELPER.new"; then
        mv "$DB_HELPER.new" "$DB_HELPER"; chmod 644 "$DB_HELPER"
    else
        rm -f "$DB_HELPER.new"
    fi
fi
if [ -f "$DB_HELPER" ]; then
    # shellcheck source=u5gmax-db.sh
    . "$DB_HELPER"
else
    db_get_modem_ip()      { DB_ERROR="u5gmax-db.sh missing in $DATA_DIR (run 'u5gmax-bandfix update')"; DB_BACKEND_USED=none; return 2; }
    db_get_ssh_creds()     { db_get_modem_ip; }
    neigh_find_modem_ip()  { DB_ERROR="u5gmax-db.sh missing"; return 2; }
    modem_install_dropbear_key() { return 0; }
        WWAN_CTL="uiwwand-ctl"
    db_status_line()       { printf 'unavailable'; }
    db_info()              { printf 'u5gmax-db.sh is missing in %s — run: u5gmax-bandfix update\n' "$DATA_DIR"; }
    # shellcheck disable=SC2034  # same globals the real helper sets
    DB_RESULT=""; DB_ERROR=""; DB_BACKEND_USED=""; DB_SSH_USER=""; DB_SSH_PASS=""; NEIGH_METHOD=""
fi

# resolve_ip — modem IP from the UniFi database, else last_ip.txt. Runs in the current shell (no $(...)) and sets:
#   U5G_IP_FOUND  the IP (empty when unknown)
#   U5G_IP_SRC    database | cache | ""
#   U5G_IP_DBRC   return code of db_get_modem_ip (0 found, 1 not in database, 2 database unavailable, 3 query failed)
#   U5G_IP_NOTE   why the database did not give the IP
resolve_ip() {
    local _c=""
    U5G_IP_FOUND=""; U5G_IP_SRC=""; U5G_IP_NOTE=""; U5G_IP_DBRC=0
    db_get_modem_ip || U5G_IP_DBRC=$?
    if [ "$U5G_IP_DBRC" -eq 0 ]; then
        U5G_IP_FOUND="$DB_RESULT"; U5G_IP_SRC="database"
        return 0
    fi
    U5G_IP_NOTE="$DB_ERROR"
    [ -f "$DATA_DIR/last_ip.txt" ] && _c=$(tr -d '\r\n' < "$DATA_DIR/last_ip.txt")
    if printf '%s' "$_c" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
        U5G_IP_FOUND="$_c"; U5G_IP_SRC="cache"
        return 0
    fi
    return 1
}

# Human-readable "why we have no (fresh) IP" for messages
ip_unknown_msg() {
    if [ "$U5G_IP_DBRC" -eq 1 ]; then
        printf 'U5G-Max not found in the UniFi database (%s).' "$U5G_IP_NOTE"
    else
        printf "Modem IP unknown: database unavailable (%s) and no cached IP. Run 'u5gmax-bandfix dbinfo'." "$U5G_IP_NOTE"
    fi
}

get_last_run() {
    if [ -f "$LOG_FILE" ]; then
        grep -E "^\[" "$LOG_FILE" | tail -1 | grep -oE '^\[[0-9 :-]+\]' | tr -d '[]' || echo "never"
    else
        echo "never"
    fi
}

get_last_result() {
    [ -f "$LOG_FILE" ] || { printf "—"; return; }
    local line
    line=$(grep -E "\] (OK:|VERIFIED:|ERROR:|WARNING:)" "$LOG_FILE" | tail -1)
    [ -z "$line" ] && { printf "—"; return; }
    if echo "$line" | grep -q "OK:"; then
        printf "${G}✓ ${PROFILE_NAME}-compliant${NC}"
    elif echo "$line" | grep -q "VERIFIED:"; then
        printf "${G}✓ Fixed & verified${NC}"
    elif echo "$line" | grep -qi "database unavailable"; then
        printf "${Y}⚠ Database unavailable — modem IP not checked${NC}"
    elif echo "$line" | grep -q "WARNING: SSH"; then
        printf "${Y}⚠ Modem offline${NC}"
    elif echo "$line" | grep -q "WCDMA"; then
        printf "${Y}⚠ WCDMA recovery${NC}"
    elif echo "$line" | grep -q "timed out\|timeout"; then
        printf "${Y}⚠ Database timeout${NC}"
    elif echo "$line" | grep -q "ERROR:"; then
        printf "${R}✗ Error — see logs${NC}"
    else
        printf "${Y}⚠ Unknown${NC}"
    fi
}

cron_status() {
    local when
    [ -f "$CRON_FILE" ] || { echo "NOT INSTALLED"; return; }
    when=$(awk '$7 ~ /band-fix\.sh$/ {print $1; exit}' "$CRON_FILE")
    case "$when" in
        "*")  printf 'active (every minute)' ;;
        */*)  printf 'active (every %s min)' "${when#*/}" ;;
        *)    printf 'active (hourly at :%02d)' "${when:-0}" ;;
    esac
}

# Parse a comma-separated day list (1=Monday .. 7=Sunday, as shown in the menu) into
# cron's own dow numbering (0=Sunday, 1=Monday .. 6=Saturday). Echoes the result in
# Mon..Sun order; returns 1 if the input contains no valid day.
_parse_weekdays() {
    local _norm _tok _toks
    local _mon=0 _tue=0 _wed=0 _thu=0 _fri=0 _sat=0 _sun=0
    _norm=$(printf '%s' "$1" | tr -d '[:space:]')
    IFS=',' read -ra _toks <<< "$_norm"
    for _tok in "${_toks[@]}"; do
        case "$_tok" in
            1) _mon=1 ;;
            2) _tue=1 ;;
            3) _wed=1 ;;
            4) _thu=1 ;;
            5) _fri=1 ;;
            6) _sat=1 ;;
            7) _sun=1 ;;
            "") ;;
            *) return 1 ;;
        esac
    done
    local _out=""
    [ "$_mon" = 1 ] && _out="${_out:+$_out,}1"
    [ "$_tue" = 1 ] && _out="${_out:+$_out,}2"
    [ "$_wed" = 1 ] && _out="${_out:+$_out,}3"
    [ "$_thu" = 1 ] && _out="${_out:+$_out,}4"
    [ "$_fri" = 1 ] && _out="${_out:+$_out,}5"
    [ "$_sat" = 1 ] && _out="${_out:+$_out,}6"
    [ "$_sun" = 1 ] && _out="${_out:+$_out,}0"
    [ -z "$_out" ] && return 1
    printf '%s' "$_out"
}

# Render a cron dow csv (0=Sunday..6=Saturday) as human-readable "Mon,Wed,Fri" (Mon..Sun order).
_weekday_label() {
    local _tok _toks
    local _mon=0 _tue=0 _wed=0 _thu=0 _fri=0 _sat=0 _sun=0
    IFS=',' read -ra _toks <<< "${1:-}"
    for _tok in "${_toks[@]}"; do
        case "$_tok" in
            1) _mon=1 ;; 2) _tue=1 ;; 3) _wed=1 ;; 4) _thu=1 ;;
            5) _fri=1 ;; 6) _sat=1 ;; 0) _sun=1 ;;
        esac
    done
    local _out=""
    [ "$_mon" = 1 ] && _out="${_out:+$_out,}Mon"
    [ "$_tue" = 1 ] && _out="${_out:+$_out,}Tue"
    [ "$_wed" = 1 ] && _out="${_out:+$_out,}Wed"
    [ "$_thu" = 1 ] && _out="${_out:+$_out,}Thu"
    [ "$_fri" = 1 ] && _out="${_out:+$_out,}Fri"
    [ "$_sat" = 1 ] && _out="${_out:+$_out,}Sat"
    [ "$_sun" = 1 ] && _out="${_out:+$_out,}Sun"
    printf '%s' "$_out"
}

get_reboot_status() {
    source "$CONFIG" 2>/dev/null || true
    local _rtime="${REBOOT_TIME:-}"
    local _rsched="${REBOOT_SCHEDULE:-}"
    if [ -z "$_rtime" ]; then
        printf "not scheduled"
    elif [ "$_rsched" = "weekly" ]; then
        printf "${Y}⚠ scheduled weekly %s %s (%s)" "$(_weekday_label "${REBOOT_DAYS:-}")" "$_rtime" "$(date +%Z)"
    else
        printf "${Y}⚠ scheduled %s %s (%s)" "$_rsched" "$_rtime" "$(date +%Z)"
    fi
}

ssh_opts() {
    echo "-i $SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$KNOWN_HOSTS"
}

load_config() {
    [ -f "$CONFIG" ] || die "Not installed. Run install.sh first."
    # shellcheck source=/dev/null
    source "$CONFIG"
    : "${SSH_USER:?}"
    _resolve_band_profile
}

# ── Header ────────────────────────────────────────────────────────────────────

# ── Serving band / signal — fetched once at CLI startup, cached for the
# session (print_header runs on every menu redraw; a live SSH call there
# would make every keypress depend on modem/cellular latency).
SIGNAL_SUMMARY="—"

SIGNAL_OK=0; SIGNAL_TS=0

refresh_signal_summary() {
    local ip raw
    SIGNAL_TS=$(date +%s); SIGNAL_OK=0
    # band-fix.sh may have rewritten SSH_USER in the config since this menu started (UniFi rotates it): follow it
    local _u; _u=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_USER:-}")
    [ -n "$_u" ] && printf '%s' "$_u" | grep -qE '^[a-zA-Z0-9_-]{1,32}$' && SSH_USER="$_u"
    resolve_ip || true
    ip="$U5G_IP_FOUND"
    if [ -z "$ip" ]; then
        if [ "$U5G_IP_DBRC" -eq 1 ]; then
            SIGNAL_SUMMARY="${R}modem not found in UniFi${NC}"
        else
            SIGNAL_SUMMARY="${Y}unavailable (modem IP unknown: database unavailable)${NC}"
        fi
        return
    fi
    raw=$(printf '{"method":"get-radio-status"}' | timeout 8 ssh \
        -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=5 \
        -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" \
        "${SSH_USER}@${ip}" "$WWAN_CTL" 2>/dev/null) || true
    if [ -z "$raw" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
        return
    fi
    SIGNAL_SUMMARY=$(printf '%s' "$raw" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)["result"]
except Exception:
    print("unavailable")
    sys.exit()
mode = d.get("mode", "?")
nr, lte = [], []
for c in d.get("ca-nr") or []:
    b = "n" + str(c["band"])
    if b not in nr:
        nr.append(b)
for c in d.get("ca-lte") or []:
    b = "B" + str(c["band"])
    if b not in lte:
        lte.append(b)
pct = d.get("signal-percent")
desc = (d.get("signal", "") or "").split(" signal")[0]
parts = []
if nr:
    parts.append(mode + " " + "+".join(nr))
if lte:
    parts.append("LTE " + "+".join(lte))
if not parts and mode != "?":
    parts.append(mode)
if not parts and pct is None:
    print("unavailable")
else:
    suffix = " · " + str(pct) + "% (" + desc + ")" if pct is not None else ""
    print(", ".join(parts) + suffix)
' 2>/dev/null) || true
    if [ -z "$SIGNAL_SUMMARY" ]; then
        SIGNAL_SUMMARY="${Y}unavailable${NC}"
    fi
    case "$SIGNAL_SUMMARY" in *unavailable*|*offline*) ;; *) SIGNAL_OK=1 ;; esac
}

# Self-heal: a failed fetch is not cached for the whole session. Every menu redraw retries it, at most once per 30 s,
# and only while it is failing (a working summary is never refetched: no SSH call per keypress).
maybe_refresh_signal() {
    [ "$SIGNAL_OK" = 1 ] && return 0
    [ $(( $(date +%s) - SIGNAL_TS )) -ge 30 ] && refresh_signal_summary
    return 0
}

print_header() {
    local u5g_ip cron last_run result reboot_status db_line
    resolve_ip || true
    if [ "$U5G_IP_SRC" = "database" ]; then
        u5g_ip="$U5G_IP_FOUND"
    elif [ "$U5G_IP_SRC" = "cache" ]; then
        u5g_ip="$U5G_IP_FOUND ${Y}(cached — not checked against UniFi)${NC}"
    elif [ "$U5G_IP_DBRC" -eq 1 ]; then
        u5g_ip="${R}not found in UniFi${NC}"
    else
        u5g_ip="${Y}unknown (database unavailable)${NC}"
    fi
    db_line=$(db_status_line)
    [ "$db_line" = "unavailable" ] && db_line="${Y}unavailable${NC} — run 'u5gmax-bandfix dbinfo'"
    cron=$(cron_status)
    last_run=$(get_last_run)
    result=$(get_last_result)
    reboot_status=$(get_reboot_status)

    clear
    printf "${C}"
    printf '╔══════════════════════════════════════════════╗\n'
    printf '║            u5gmax-bandfix  v%-5s            ║\n' "$VERSION"
    printf '║   %-42s ║\n' "${PROFILE_NAME} - UniFi U5G-Max"
    printf '╠══════════════════════════════════════════════╣\n'
    printf "${NC}"
    printf "  ${W}U5G-Max IP:${NC}  ${u5g_ip}\n"
    printf "  ${W}Database:${NC}    %b\n" "$db_line"
    printf "  ${W}Cron:${NC}        %s\n" "$cron"
    printf "  ${W}Last run:${NC}    %s\n" "$last_run"
    printf "  ${W}Result:${NC}      %s\n" "$result"
    printf "  ${W}Signal:${NC}      %b\n" "$SIGNAL_SUMMARY"   # %b: the summary carries colour codes as text (\033[..m)
    printf "  ${W}Reboot:${NC}      %s\n" "$reboot_status"
    printf "${C}"
    printf '╠══════════════════════════════════════════════╣\n'
    printf "${NC}"
}

# ── Menu ──────────────────────────────────────────────────────────────────────
print_menu() {
    printf "  ${W}1)${NC} Force band check now\n"
    printf "  ${W}2)${NC} Show current band status\n"
    printf "  ${W}3)${NC} Switch ISP profile\n"
    printf "  ${W}4)${NC} Show logs\n"
    printf "  ${W}5)${NC} Reinstall SSH key on U5G-Max\n"
    printf "  ${W}6)${NC} Update to latest version\n"
    printf "  ${W}7)${NC} Uninstall\n"
    printf "  ${W}8)${NC} Schedule reboot (once / daily / weekly)\n"
    printf "  ${W}9)${NC} Database info (MongoDB / PostgreSQL)\n"
    printf "  ${W}0)${NC} Exit\n"
    printf "${C}"
    printf '╚══════════════════════════════════════════════╝\n'
    printf "${NC}"
}

# ── Actions ───────────────────────────────────────────────────────────────────

action_force_check() {
    printf "\n${Y}Running band check...${NC}\n\n"
    [ -f "$BAND_FIX" ] || die "band-fix.sh not found at $BAND_FIX"
    bash "$BAND_FIX" && printf "\n${G}✓ Done.${NC}\n" || printf "\n${R}✗ Check failed — see logs.${NC}\n"
    pause
}

action_band_status() {
    load_config
    local u5g_ip iccid current
    if ! resolve_ip; then printf "\n${R}%s${NC}\n" "$(ip_unknown_msg)"; pause; return; fi
    u5g_ip="$U5G_IP_FOUND"
    if [ "$U5G_IP_SRC" = "cache" ]; then
        printf "\n${Y}Using cached IP %s — the UniFi database is unavailable (%s).${NC}\n" "$u5g_ip" "$U5G_IP_NOTE"
    fi

    printf "\n${Y}Querying U5G-Max band configuration...${NC}\n"

    # Try SSH — if it fails, rescan host key (modem reboot regenerates host keys on tmpfs)
    _try_ssh() {
        local _ip="$1"
        ssh $(ssh_opts) "${SSH_USER}@${_ip}" "exit 0" < /dev/null 2>/dev/null
    }

    _reinstall_ssh_key() {
        local _ip="$1"
        local _pass; _pass=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_PASS:-}")
        if [ -z "$_pass" ] && db_get_ssh_creds; then _pass="$DB_SSH_PASS"; DB_SSH_PASS=""; fi
        [ -z "$_pass" ] || [ "$_pass" = "null" ] && return 1
        local _pf; _pf=$(mktemp /tmp/.cli-pw-XXXXXX)
        chmod 600 "$_pf"
        printf '%s' "$_pass" > "$_pf"
        sshpass -f "$_pf" ssh-copy-id \
            -i "$SSH_KEY.pub" \
            -o StrictHostKeyChecking=yes \
            -o UserKnownHostsFile="$KNOWN_HOSTS" \
            -o ConnectTimeout=10 \
            "${SSH_USER}@${_ip}" < /dev/null 2>/dev/null
        local _rc=$?
        if [ "$_rc" -eq 0 ]; then modem_install_dropbear_key "$_pf" "${SSH_USER}@${_ip}" || _rc=1; fi
        rm -f "$_pf"
        return $_rc
    }

    if ! _try_ssh "$u5g_ip"; then
        printf "${Y}SSH failed — rescanning host key (modem may have rebooted)...${NC}\n"
        ssh-keyscan -T 10 "$u5g_ip" > "$KNOWN_HOSTS" 2>/dev/null || true
        if ! _try_ssh "$u5g_ip"; then
            printf "${Y}SSH key lost (modem tmpfs wiped) — reinstalling key...${NC}\n"
            if _reinstall_ssh_key "$u5g_ip" && _try_ssh "$u5g_ip"; then
                printf "${G}SSH key reinstalled successfully.${NC}\n"
            else
                printf "${Y}Still unreachable — waiting for modem to come online (max 5 min)...${NC}\n"
                local attempt=1
                while [ "$attempt" -le 10 ]; do
                    printf "  Attempt %d/10 — retrying in 30s...\r" "$attempt"
                    sleep 30
                    # Fresh IP: database, else neighbour table (unverified fallback), else the cached one
                    if db_get_modem_ip; then
                        u5g_ip="$DB_RESULT"
                    elif neigh_find_modem_ip "" 2>/dev/null; then
                        [ "$DB_RESULT" != "$u5g_ip" ] && printf "\n  Neighbour table suggests %s (unverified)\n" "$DB_RESULT"
                        u5g_ip="$DB_RESULT"
                    fi
                    ssh-keyscan -T 10 "$u5g_ip" > "$KNOWN_HOSTS" 2>/dev/null || true
                    _reinstall_ssh_key "$u5g_ip" 2>/dev/null || true
                    _try_ssh "$u5g_ip" && break
                    attempt=$((attempt+1))
                done
                if ! _try_ssh "$u5g_ip"; then
                    if [ "$U5G_IP_SRC" = "cache" ]; then
                        printf "\n${R}No SSH to %s within 5 minutes. The database is unavailable, so we could not check for a new modem IP.${NC}\n" "$u5g_ip"
                        printf "Run 'u5gmax-bandfix dbinfo', set MODEM_MAC in %s, or write the current IP to %s.\n" "$CONFIG" "$DATA_DIR/last_ip.txt"
                    else
                        printf "\n${R}U5G-Max did not come online within 5 minutes.${NC}\n"
                    fi
                    pause; return
                fi
                printf '%s\n' "$u5g_ip" > "$DATA_DIR/last_ip.txt"
            fi
        fi
        printf "${G}Connected to %s${NC}\n" "$u5g_ip"
    fi

    # Get live ICCID
    iccid=$(printf '{"method":"get-sim-state"}' \
        | ssh $(ssh_opts) "${SSH_USER}@${u5g_ip}" "$WWAN_CTL" 2>/dev/null \
        | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['result']['iccid'])" 2>/dev/null) || iccid="${ICCID_CACHE:-}"

    [ -z "$iccid" ] && { printf "${R}Could not read ICCID.${NC}\n"; pause; return; }

    # Live preference first (parameter-less form); fall back to the stored per-SIM profile
    current=$(printf '{"method":"get-radio-pref"}' \
        | ssh $(ssh_opts) "${SSH_USER}@${u5g_ip}" "$WWAN_CTL" 2>/dev/null) || current=""
    if ! printf '%s' "$current" | grep -q '"mode"'; then
        current=$(printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}' "$iccid" \
            | ssh $(ssh_opts) "${SSH_USER}@${u5g_ip}" "$WWAN_CTL" 2>/dev/null) || \
            { printf "${R}Could not read band config from modem.${NC}\n"; pause; return; }
    fi

    printf "\n${W}ICCID:${NC} %s\n\n" "$iccid"

    python3 - "$current" "$LTE_REQUIRED" "$NR5G_SA_REQUIRED" "$NR5G_NSA_REQUIRED" << 'PYEOF'
import json, sys

def _bands(s):
    return {int(b) for b in s.split(",") if b.strip().isdigit()}

REQUIRED = {
    "lte_band":      _bands(sys.argv[2]),
    "nr5g_sa_band":  _bands(sys.argv[3]),
    "nr5g_nsa_band": _bands(sys.argv[4]),
}

GREEN = "\033[0;32m"
RED   = "\033[0;31m"
BOLD  = "\033[1m"
NC    = "\033[0m"

ok = True
try:
    data = json.loads(sys.argv[1])
    result = data.get("result", {})
    labels = {
        "lte_band":      "LTE bands    ",
        "nr5g_sa_band":  "NR5G SA bands",
        "nr5g_nsa_band": "NR5G NSA bands",
    }
    for key, req in REQUIRED.items():
        val = result.get(key, "")
        actual = {int(b) for b in val.split(",") if b.strip().isdigit()} if val else set()
        extra = sorted(actual - req)
        missing = sorted(req - actual)
        if actual == req:
            status = f"{GREEN}✓ compliant{NC}"
        else:
            parts = []
            if extra:   parts.append(f"extra={extra}")
            if missing: parts.append(f"missing={missing}")
            status = f"{RED}✗ Non-compliant — {', '.join(parts)}{NC}"
            ok = False
        print(f"  {BOLD}{labels[key]}:{NC} {val or '(empty)'}")
        print(f"               → {status}")
        print()
except Exception as e:
    print(f"Parse error: {e}")
    ok = False

sys.exit(0 if ok else 1)
PYEOF
    local _pyrc=$?
    if [ "$_pyrc" -ne 0 ]; then
        read -r -p "  Bands are non-compliant. Apply ${PROFILE_NAME} fix now? [Y/n] " _confirm
        case "${_confirm:-Y}" in
            [Yy]|"") bash "$BAND_FIX" && printf "\n${G}✓ Fix applied.${NC}\n" || printf "\n${R}✗ Fix failed — see logs.${NC}\n" ;;
            *) printf "Skipped.\n" ;;
        esac
    fi
    pause
}

_write_profile_to_config() {
    # For built-in profiles, only PROFILE is persisted — band lists are always
    # re-derived from PROFILE via _resolve_band_profile, so a version update that
    # changes a profile's band spec applies on the next run without a manual switch.
    # For the "custom" profile there's nothing to derive: the band lists ARE the
    # user's choice, so they're persisted alongside PROFILE.
    {
        grep -v "^PROFILE=\|^PROFILE_NAME=\|^MODEM_MODEL=\|^LTE_REQUIRED=\|^NR5G_SA_REQUIRED=\|^NR5G_NSA_REQUIRED=" "$CONFIG"
        printf 'PROFILE="%s"\n' "$PROFILE"
        if [ "$PROFILE" = "custom" ]; then
            printf 'LTE_REQUIRED="%s"\n' "$LTE_REQUIRED"
            printf 'NR5G_SA_REQUIRED="%s"\n' "$NR5G_SA_REQUIRED"
            printf 'NR5G_NSA_REQUIRED="%s"\n' "$NR5G_NSA_REQUIRED"
        fi
    } > "$CONFIG.tmp" && mv "$CONFIG.tmp" "$CONFIG"
    chmod 600 "$CONFIG"
}

action_switch_profile() {
    load_config

    printf "\n${Y}Switch ISP profile${NC}\n\n"
    printf "  ${W}1)${NC} Odido NL       — LTE B1/3/7/32/38, NR5G n1/3/7/38/78\n"
    printf "  ${W}2)${NC} Free Mobile FR — LTE B1/3/7/8/20/28,  NR5G n1/28/78\n"
    printf "  ${W}3)${NC} Custom         — pick your own bands from a list\n"
    printf "  ${W}0)${NC} Cancel\n"
    printf "\n  Current: ${W}${PROFILE_NAME}${NC}\n\n"
    read -r -p "  Choose: " _PCHOICE

    case "${_PCHOICE}" in
        1) PROFILE="odido" ;;
        2) PROFILE="freemobile" ;;
        3)
            PROFILE="custom"
            PROFILE_NAME="Custom"
            MODEM_MODEL="auto-detected"
            _preselect_lte="${LTE_REQUIRED:-}"
            _preselect_sa="${NR5G_SA_REQUIRED:-}"

            LTE_REQUIRED=$(select_bands "LTE bands" "$_preselect_lte" "${LTE_BAND_LIST[@]}")
            if [ -z "$LTE_REQUIRED" ]; then
                printf "${R}No LTE bands selected — cancelled.${NC}\n"; pause; return
            fi

            NR5G_SA_REQUIRED=$(select_bands "NR5G SA bands" "$_preselect_sa" "${NR_BAND_LIST[@]}")
            if [ -z "$NR5G_SA_REQUIRED" ]; then
                printf "${R}No NR5G SA bands selected — cancelled.${NC}\n"; pause; return
            fi

            printf "\n  Use the same bands for NR5G NSA? [Y/n]: "
            read -r _same_nsa
            case "${_same_nsa:-Y}" in
                [Yy]|"") NR5G_NSA_REQUIRED="$NR5G_SA_REQUIRED" ;;
                *) NR5G_NSA_REQUIRED=$(select_bands "NR5G NSA bands" "$NR5G_SA_REQUIRED" "${NR_BAND_LIST[@]}") ;;
            esac
            if [ -z "$NR5G_NSA_REQUIRED" ]; then
                printf "${R}No NR5G NSA bands selected — cancelled.${NC}\n"; pause; return
            fi
            ;;
        0) return ;;
        *) printf "${R}Invalid choice.${NC}\n"; pause; return ;;
    esac
    [ "$PROFILE" != "custom" ] && _resolve_band_profile

    _write_profile_to_config
    printf "\n${G}✓ Profile switched to ${PROFILE_NAME}.${NC}\n"
    printf "  LTE bands:     ${W}%s${NC}\n" "$LTE_REQUIRED"
    printf "  NR5G SA bands: ${W}%s${NC}\n" "$NR5G_SA_REQUIRED"
    printf "  NR5G NSA bands:${W}%s${NC}\n" "$NR5G_NSA_REQUIRED"
    read -r -p "  Run band check now? [Y/n] " _run
    case "${_run:-Y}" in
        [Yy]|"") action_force_check ;;
    esac
}

action_show_logs() {
    printf "\n${Y}Last 50 lines of %s:${NC}\n\n" "$LOG_FILE"
    if [ -f "$LOG_FILE" ]; then
        tail -50 "$LOG_FILE"
    else
        printf "(no log file yet)\n"
    fi
    printf "\n"
    read -r -p "Follow log live? [y/N] " FOLLOW
    if [[ "$FOLLOW" =~ ^[Yy]$ ]]; then
        printf "${Y}Ctrl+C to stop.${NC}\n\n"
        tail -f "$LOG_FILE"
    fi
}

action_reinstall_key() {
    load_config
    local u5g_ip ssh_pass=""
    if ! resolve_ip; then printf "\n${R}%s${NC}\n" "$(ip_unknown_msg)"; pause; return; fi
    u5g_ip="$U5G_IP_FOUND"
    [ "$U5G_IP_SRC" = "cache" ] && printf "\n${Y}Using cached IP %s — the UniFi database is unavailable (%s).${NC}\n" "$u5g_ip" "$U5G_IP_NOTE"

    printf "\n${Y}Reinstalling SSH key on U5G-Max ($u5g_ip)...${NC}\n"
    printf "Reading SSH credentials from the UniFi database...\n"
    if db_get_ssh_creds; then
        SSH_USER="$DB_SSH_USER"; ssh_pass="$DB_SSH_PASS"; DB_SSH_PASS=""
    else
        printf "${Y}Database lookup failed (%s) — using the credentials cached in config.${NC}\n" "$DB_ERROR"
        ssh_pass=$(. "$CONFIG" 2>/dev/null; printf '%s' "${SSH_PASS:-}")
    fi
    [ -z "$ssh_pass" ] || [ "$ssh_pass" = "null" ] && { printf "${R}No SSH password: database unavailable and none cached in config.${NC}\n"; pause; return; }

    # Re-scan host key (IP may have changed)
    ssh-keyscan -T 10 "$u5g_ip" > "$KNOWN_HOSTS" 2>/dev/null || true

    _PASS_FILE=$(mktemp /tmp/.udm-sshpass-XXXXXX)
    chmod 600 "$_PASS_FILE"
    printf '%s' "$ssh_pass" > "$_PASS_FILE"

    sshpass -f "$_PASS_FILE" ssh-copy-id \
        -i "$SSH_KEY.pub" \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="$KNOWN_HOSTS" \
        -o ConnectTimeout=10 \
        "${SSH_USER}@${u5g_ip}" 2>/dev/null && \
        modem_install_dropbear_key "$_PASS_FILE" "${SSH_USER}@${u5g_ip}" && \
        printf "${G}✓ SSH key reinstalled.${NC}\n" || \
        printf "${R}✗ Failed — check connectivity.${NC}\n"

    rm -f "$_PASS_FILE"
    printf '%s\n' "$u5g_ip" > "$DATA_DIR/last_ip.txt"
    pause
}

action_schedule_reboot() {
    load_config

    # Re-source config to get current reboot settings
    source "$CONFIG" 2>/dev/null || true
    local _rtime=""
    local _rsched=""
    local _rdays=""
    local _sub=""

    # If already scheduled, show management submenu
    if [ -n "${REBOOT_TIME:-}" ] && [ -f "$REBOOT_CRON_FILE" ]; then
        if [ "${REBOOT_SCHEDULE:-}" = "weekly" ]; then
            printf "\nScheduled: weekly %s %s (UTC)\n\n" "$(_weekday_label "${REBOOT_DAYS:-}")" "$REBOOT_TIME"
        else
            printf "\nScheduled: %s %s (UTC)\n\n" "$REBOOT_SCHEDULE" "$REBOOT_TIME"
        fi
        printf "  1) Cancel scheduled reboot\n"
        printf "  2) Change time\n"
        printf "  3) Change schedule type\n"
        printf "  0) Back\n"
        printf "\n  Choose: "
        read -r _sub
        case "${_sub}" in
            1)
                rm -f "$REBOOT_CRON_FILE"
                grep -v "^REBOOT_" "$CONFIG" > "$CONFIG.tmp" && mv "$CONFIG.tmp" "$CONFIG"
                printf "\n✓ Scheduled reboot cancelled.\n"
                pause; return ;;
            2)
                # Keep schedule type (and days, if weekly) — only the time changes below
                _rsched="${REBOOT_SCHEDULE:-once}"
                _rdays="${REBOOT_DAYS:-}"
                ;;
            3)
                _rtime="$REBOOT_TIME" ;;  # keep old time as default — fall through to type selection below
            0) return ;;
            *) printf "\nInvalid choice.\n"; pause; return ;;
        esac
    fi

    # Choose schedule type (skipped when only changing the time)
    if [ "${_sub:-}" != "2" ]; then
        printf "\n  Schedule type:\n"
        printf "  1) Once       — reboot one time, then remove schedule\n"
        printf "  2) Daily      — reboot every 24h at this time\n"
        printf "  3) Weekly     — reboot on chosen day(s) every week at this time\n"
        printf "  0) Cancel\n"
        printf "\n  Choose: "
        read -r _tchoice
        case "${_tchoice}" in
            1) _rsched="once" ;;
            2) _rsched="daily" ;;
            3) _rsched="weekly" ;;
            0) return ;;
            *) printf "\nInvalid choice.\n"; pause; return ;;
        esac
    fi

    # Weekly: pick day(s) — re-prompted whenever the type is (re)selected via the
    # "Change schedule type" flow (so that flow doubles as "change day(s)"), but not
    # when the submenu's "Change time" option only touches the time.
    if [ "$_rsched" = "weekly" ] && [ "${_sub:-}" != "2" ]; then
        printf "\n  Select day(s), comma-separated (e.g. 1,3,5):\n"
        printf "    1) Monday\n    2) Tuesday\n    3) Wednesday\n    4) Thursday\n"
        printf "    5) Friday\n    6) Saturday\n    7) Sunday\n"
        printf "\n  Days: "
        read -r _dinput
        if ! _rdays=$(_parse_weekdays "$_dinput"); then
            printf "\nInvalid day selection. Use numbers 1-7, comma-separated.\n"
            pause; return
        fi
    elif [ "$_rsched" != "weekly" ]; then
        _rdays=""
    fi

    # Enter time (if not already set from type/time-change)
    if [ -z "${_rtime:-}" ]; then
        _now_disp="$(date +"%H:%M %Z")"
        printf "\n  System time now: %s\n" "$_now_disp"
        printf "  Enter reboot time (HH:MM, %s): " "$(date +%Z)"
        read -r _rtime
        # Accept single-digit hour (4:00 → 04:00)
        case "$_rtime" in [0-9]:*) _rtime="0$_rtime" ;; esac
        if ! printf "%s" "$_rtime" | grep -qE "^([01][0-9]|2[0-3]):[0-5][0-9]$"; then
            printf "\nInvalid time format. Use HH:MM or H:MM (e.g. 04:30).\n"
            pause; return
        fi
    fi

    # Write REBOOT_TIME, REBOOT_SCHEDULE and (if weekly) REBOOT_DAYS to config
    local _h _m
    _h=$(printf "%s" "$_rtime" | cut -d: -f1)
    _m=$(printf "%s" "$_rtime" | cut -d: -f2)

    grep -v "^REBOOT_" "$CONFIG" > "$CONFIG.tmp"
    printf 'REBOOT_TIME="%s"\n' "$_rtime" >> "$CONFIG.tmp"
    printf 'REBOOT_SCHEDULE="%s"\n' "$_rsched" >> "$CONFIG.tmp"
    [ "$_rsched" = "weekly" ] && printf 'REBOOT_DAYS="%s"\n' "$_rdays" >> "$CONFIG.tmp"
    mv "$CONFIG.tmp" "$CONFIG"
    chmod 600 "$CONFIG"

    # Write cron entry
    if [ "$_rsched" = "once" ]; then
        # Determine today or tomorrow
        local _now_hm _today_d _today_m _tomorrow _req_hm _label
        _now_hm=$(date +%H%M)
        _req_hm=$(printf "%s" "$_rtime" | tr -d :)
        if [ "$_req_hm" -gt "$_now_hm" ] 2>/dev/null; then
            _today_d=$(date +%d)
            _today_m=$(date +%m)
            _label="today"
        else
            _today_d=$(date -d "+1 day" +%d)
            _today_m=$(date -d "+1 day" +%m)
            _label="tomorrow"
        fi
        printf "SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s %s %s * root /data/u5gmax-bandfix/reboot-modem.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1\n" "$_m" "$_h" "$_today_d" "$_today_m" > "$REBOOT_CRON_FILE"
        printf "\n✓ Reboot scheduled: %s %s (%s) — once\n" "$_label" "$_rtime" "$(date +%Z)"
    elif [ "$_rsched" = "weekly" ]; then
        printf "SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * %s root /data/u5gmax-bandfix/reboot-modem.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1\n" "$_m" "$_h" "$_rdays" > "$REBOOT_CRON_FILE"
        printf "\n✓ Reboot scheduled: weekly %s %s (%s)\n" "$(_weekday_label "$_rdays")" "$_rtime" "$(date +%Z)"
    else
        printf "SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * * root /data/u5gmax-bandfix/reboot-modem.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1\n" "$_m" "$_h" > "$REBOOT_CRON_FILE"
        printf "\n✓ Reboot scheduled: daily %s (%s)\n" "$_rtime" "$(date +%Z)"
    fi
    chmod 644 "$REBOOT_CRON_FILE"
    pause
}

action_update() {
    local _repo="royrijpma/u5gmax-bandfix" _sha="" _st _f _new
    local _files="u5gmax-db.sh band-fix.sh on-boot.sh uninstall.sh reboot-modem.sh u5gmax-bandfix.sh"

    printf "\n${Y}Looking for the latest version...${NC}\n"
    if ! command -v curl >/dev/null 2>&1; then
        printf "${R}curl not available.${NC}\n"; pause; return
    fi

    # Download by commit, not by branch name: GitHub caches branch files for 5 minutes, per file, so right after a
    # release "main" can give the old version or a mix of old and new files.
    _sha=$(curl -fsSL --max-time 20 -H 'Accept: application/vnd.github.sha' \
        "https://api.github.com/repos/$_repo/commits/main" 2>/dev/null) || _sha=""
    printf '%s' "$_sha" | grep -qE '^[0-9a-f]{40}$' || _sha="main"

    # All or nothing: install only when every file arrived and is a complete script
    _st="$DATA_DIR/.update"
    rm -rf "$_st"; mkdir -p "$_st"
    for _f in $_files; do
        if ! curl -fsSL --retry 2 --max-time 60 "https://raw.githubusercontent.com/$_repo/$_sha/$_f" -o "$_st/$_f" 2>/dev/null \
            || ! head -n 1 "$_st/$_f" | grep -q '^#!/bin/bash' || ! bash -n "$_st/$_f" 2>/dev/null; then
            rm -rf "$_st"
            printf "${R}✗ Update failed: could not download %s. Nothing was changed, version %s keeps working.${NC}\n" "$_f" "$VERSION"
            printf "  Check the internet connection and try again.\n"
            pause; return
        fi
    done
    _new=$(sed -n 's/^VERSION="\([0-9.]*\)"$/\1/p' "$_st/u5gmax-bandfix.sh" | head -n 1)

    cp "$_st/u5gmax-bandfix.sh" /usr/local/sbin/u5gmax-bandfix.new
    chmod +x /usr/local/sbin/u5gmax-bandfix.new
    for _f in $_files; do chmod +x "$_st/$_f"; mv "$_st/$_f" "$DATA_DIR/$_f"; done
    mv /usr/local/sbin/u5gmax-bandfix.new /usr/local/sbin/u5gmax-bandfix
    rm -rf "$_st"

    if [ "$_new" = "$VERSION" ]; then
        printf "${G}✓ You already have the latest version (%s).${NC}\n" "$VERSION"
        pause; return
    fi
    printf "${G}✓ Updated from %s to %s.${NC}\n" "$VERSION" "$_new"
    # Continue in the new version; its first start checks the bands (see first_start_check)
    if [ "${INTERACTIVE:-0}" = 1 ]; then exec /usr/local/sbin/u5gmax-bandfix; fi
    exec /usr/local/sbin/u5gmax-bandfix check
}

# First menu start of a new version: check the bands right away, so an update needs no manual steps
first_start_check() {
    local _vf="$DATA_DIR/.version" _w=0
    [ "$(cat "$_vf" 2>/dev/null)" = "$VERSION" ] && return 0
    [ -f "$BAND_FIX" ] && [ -f "$CONFIG" ] || return 0
    printf '%s\n' "$VERSION" > "$_vf"
    printf "\n${Y}Version %s is installed. Checking the modem, this can take a minute...${NC}\n\n" "$VERSION"
    # A check of the old version may still be running (band-fix.sh itself clears a lock older than 20 minutes)
    while [ -n "$(find "$DATA_DIR/.lock" -maxdepth 0 -mmin -20 2>/dev/null)" ] && [ "$_w" -lt 90 ]; do sleep 3; _w=$((_w + 3)); done
    bash "$BAND_FIX" || true
    pause
}

action_dbinfo() {
    printf "\n"
    db_info
}

action_uninstall() {
    printf "\n${R}${BOLD}WARNING: This will remove u5gmax-bandfix completely.${NC}\n"
    printf "The U5G-Max will revert to all-bands on next reboot.\n\n"
    read -r -p "Type 'yes' to confirm: " CONFIRM
    [ "$CONFIRM" = "yes" ] || { printf "Cancelled.\n"; pause; return; }

    local UNINSTALL
    UNINSTALL="$(dirname "$BAND_FIX")/uninstall.sh"
    # Try local uninstall.sh first, then fall back to same dir as this script
    [ -f "$UNINSTALL" ] || UNINSTALL="/usr/local/sbin/u5gmax-bandfix-uninstall"

    if [ -f "$UNINSTALL" ]; then
        bash "$UNINSTALL"
        rm -f /usr/local/sbin/u5gmax-bandfix
        printf "\n${G}Done. u5gmax-bandfix removed.${NC}\n"
        exit 0
    else
        printf "${R}Uninstall script not found at %s${NC}\n" "$UNINSTALL"
        pause
    fi
}

# ── Main loop ─────────────────────────────────────────────────────────────────
# Non-interactive mode: u5gmax-bandfix check|status|profile|logs|update|uninstall|reboot-schedule|dbinfo
if [ $# -gt 0 ]; then
    case "$1" in
        check)     action_force_check ;;
        status)    action_band_status ;;
        profile)   action_switch_profile ;;
        logs)      action_show_logs ;;
        update)    action_update ;;
        uninstall) action_uninstall ;;
        reboot-schedule) action_schedule_reboot ;;
        dbinfo)    action_dbinfo ;;
        *)
            printf "Usage: u5gmax-bandfix [check|status|profile|logs|update|uninstall|reboot-schedule|dbinfo]\n"
            printf "       u5gmax-bandfix          (interactive menu)\n"
            exit 1
            ;;
    esac
    exit 0
fi

# Interactive menu — fetch fresh signal/band data once at startup (cached
# for the rest of the session, see refresh_signal_summary comment above).
INTERACTIVE=1
first_start_check
refresh_signal_summary
while true; do
    maybe_refresh_signal
    print_header
    print_menu
    printf "\n  ${W}Choose:${NC} "
    read -r CHOICE

    case "$CHOICE" in
        1) action_force_check; refresh_signal_summary ;;
        2) action_band_status ;;
        3) action_switch_profile; refresh_signal_summary ;;
        4) action_show_logs ;;
        5) action_reinstall_key; refresh_signal_summary ;;
        6) action_update ;;
        7) action_uninstall ;;
        8) action_schedule_reboot; refresh_signal_summary ;;
        9) action_dbinfo; pause ;;
        0) clear; exit 0 ;;
        *) printf "\n${R}Invalid choice.${NC}\n"; sleep 1 ;;
    esac
done
