#!/bin/bash
# on-boot.sh — u5gmax-bandfix boot-time band enforcement
# Called via @reboot cron entry — not via on_boot.d (not available on UCG Fiber)
# Waits for U5G-Max to appear in the UniFi database (MongoDB or PostgreSQL, see u5gmax-db.sh),
# then runs immediate band fix. Without a usable database it waits for SSH on the cached IP instead.

set -euo pipefail
exec </dev/null

SCRIPT_DEST="/data/u5gmax-bandfix/band-fix.sh"
CRON_FILE="/etc/cron.d/u5gmax-bandfix"
LOG_FILE="/data/u5gmax-bandfix/band-fix.log"
TMP_DIR="/data/u5gmax-bandfix/tmp"
DATA_DIR="/data/u5gmax-bandfix"

log() {
    printf '[%s] on-boot: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

[ -f "$SCRIPT_DEST" ] || { log "band-fix.sh not found — skipping"; exit 0; }

mkdir -p "$TMP_DIR"
chmod 700 "$TMP_DIR"
trap 'rm -f "$TMP_DIR/on-boot-ip.txt" "$TMP_DIR"/db_* "$TMP_DIR"/neigh_*' EXIT

# Restore cron job if wiped by a firmware update
if [ ! -f "$CRON_FILE" ]; then
    log "Cron job missing — restoring..."
    cat > "$CRON_FILE" << 'EOF'
# u5gmax-bandfix: Odido NL band enforcement for U5G-Max
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
@reboot root /data/u5gmax-bandfix/on-boot.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1
5 * * * * root /data/u5gmax-bandfix/band-fix.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1
EOF
    chmod 644 "$CRON_FILE"
    log "Cron job restored"
fi

# Restore scheduled reboot cron entry if wiped by a firmware update
REBOOT_CRON_FILE="/etc/cron.d/u5gmax-reboot"
CONFIG_FILE="/data/u5gmax-bandfix/config"
if [ ! -f "$REBOOT_CRON_FILE" ] && [ -f "$CONFIG_FILE" ]; then
    _rtime="" _rsched="" _rdays=""
    # shellcheck source=/dev/null
    . "$CONFIG_FILE" 2>/dev/null || true
    _rtime="${REBOOT_TIME:-}"
    _rsched="${REBOOT_SCHEDULE:-}"
    _rdays="${REBOOT_DAYS:-}"
    if [ -n "$_rtime" ] && [ -n "$_rsched" ]; then
        _h=$(printf '%s' "$_rtime" | cut -d: -f1)
        _m=$(printf '%s' "$_rtime" | cut -d: -f2)
        if [ "$_rsched" = "daily" ]; then
            printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * * root /data/u5gmax-bandfix/reboot-modem.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1\n' \
                "$_m" "$_h" > "$REBOOT_CRON_FILE"
            chmod 644 "$REBOOT_CRON_FILE"
            log "Reboot schedule restored: daily $_rtime (UTC)"
        elif [ "$_rsched" = "weekly" ] && [ -n "$_rdays" ]; then
            printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin\n%s %s * * %s root /data/u5gmax-bandfix/reboot-modem.sh >> /data/u5gmax-bandfix/band-fix.log 2>&1\n' \
                "$_m" "$_h" "$_rdays" > "$REBOOT_CRON_FILE"
            chmod 644 "$REBOOT_CRON_FILE"
            log "Reboot schedule restored: weekly ($_rdays) $_rtime (UTC)"
        fi
        # one-time schedules are not restored on boot — the scheduled time has likely passed
    fi
fi

# Restore CLI command if wiped by a firmware update
CLI_DEST="/usr/local/sbin/u5gmax-bandfix"
CLI_SRC="/data/u5gmax-bandfix/u5gmax-bandfix.sh"
if [ ! -f "$CLI_DEST" ]; then
    log "CLI command missing — restoring..."
    if [ -f "$CLI_SRC" ]; then
        cp "$CLI_SRC" "$CLI_DEST"
        chmod +x "$CLI_DEST"
        log "CLI restored from $CLI_SRC"
    elif command -v curl >/dev/null 2>&1; then
        curl -sSL "https://raw.githubusercontent.com/royrijpma/u5gmax-bandfix/main/u5gmax-bandfix.sh" \
            -o "$CLI_DEST" 2>/dev/null && chmod +x "$CLI_DEST" && \
            log "CLI restored from GitHub" || log "CLI restore from GitHub failed"
    else
        log "CLI restore failed — no local copy and no curl"
    fi
fi

# Database settings (DB_BACKEND, PG_*) live in the config
if [ -f "$DATA_DIR/config" ]; then
    # shellcheck source=/dev/null
    . "$DATA_DIR/config" 2>/dev/null || true
fi
if [ -f "$DATA_DIR/u5gmax-db.sh" ]; then
    # shellcheck source=u5gmax-db.sh
    . "$DATA_DIR/u5gmax-db.sh"
else
    db_get_modem_ip() { DB_ERROR="u5gmax-db.sh missing (run 'u5gmax-bandfix update')"; return 2; }
fi

# _port22_open <ip> — is sshd on the modem answering? (bash /dev/tcp, background+SIGKILL, 10s max)
_port22_open() {
    local _rc=0
    ( exec 3<>"/dev/tcp/$1/22" ) 2>/dev/null &
    local _pid=$!
    ( sleep 10 && kill -9 "$_pid" 2>/dev/null ) >/dev/null 2>&1 &
    local _kpid=$!
    { wait "$_pid" 2>/dev/null; } || _rc=$?
    kill "$_kpid" 2>/dev/null; wait "$_kpid" 2>/dev/null || true
    return $_rc
}

_run_fix() {
    "$SCRIPT_DEST" >> "$LOG_FILE" 2>&1 && \
        log "Boot fix applied successfully" || \
        log "band-fix exited with error (will retry via hourly cron)"
    exit 0
}

# Poll the database until U5G-Max appears (max 10 min — modem may boot slower than gateway).
# The helper runs every query in the background with kill -9 and a tempfile (mongo 3.6 hangs in pipelines
# without a TTY). When the database is unavailable (e.g. PostgreSQL not configured yet), we do not wait 10
# minutes for nothing: we wait until sshd answers on the cached IP and let band-fix.sh do the rest.
log "Waiting for U5G-Max to appear in the UniFi database..."
_cached_ip=""
[ -f "$DATA_DIR/last_ip.txt" ] && _cached_ip=$(tr -d '\r\n' < "$DATA_DIR/last_ip.txt")
printf '%s' "$_cached_ip" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || _cached_ip=""
_db_down=0
i=1
while [ $i -le 20 ]; do
    if [ "$_db_down" -eq 0 ]; then
        _drc=0; db_get_modem_ip || _drc=$?
        if [ "$_drc" -eq 0 ]; then
            log "U5G-Max online at $DB_RESULT — running band-fix..."
            _run_fix
        fi
        if [ "$_drc" -eq 2 ]; then
            _db_down=1
            if [ -n "$_cached_ip" ]; then
                log "Database unavailable ($DB_ERROR) — waiting for SSH on cached IP $_cached_ip instead"
            else
                log "Database unavailable ($DB_ERROR) and no cached IP — running band-fix once (it tries the neighbour table)"
                _run_fix
            fi
        fi
    fi
    if [ "$_db_down" -eq 1 ] && _port22_open "$_cached_ip"; then
        log "SSH port open on cached IP $_cached_ip — running band-fix..."
        _run_fix
    fi
    log "Not ready yet (attempt $i/20) — waiting 30s..."
    sleep 30
    i=$((i+1))
done

if [ "$_db_down" -eq 1 ]; then
    log "Cached IP $_cached_ip did not answer within 10 minutes (modem may have a new IP) — running band-fix once anyway"
    _run_fix
fi
log "U5G-Max did not appear within 10 minutes — band-fix will run via hourly cron"
