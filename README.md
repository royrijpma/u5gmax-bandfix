# u5gmax-bandfix

Automatically enforce ISP band restrictions on the UniFi U5G-Max modem — persistently, from the Cloud Gateway.

Supports **Odido NL** and **Free Mobile FR** out of the box, plus a **Custom** profile with an interactive band picker for any other ISP/country. Switching profiles takes one command.

The modem is detected automatically by searching for any `UMBBE*` model in the controller database (MongoDB, or PostgreSQL on newer UniFi versions) — works regardless of hardware revision (UMBBE630, UMBBE631, or future variants). If the database cannot be read, the scripts fall back to the cached IP and to the modem's MAC address (`MODEM_MAC` in the config).

> Inspired by [udm-iptv](https://github.com/fabianishere/udm-iptv)

---

## Changelog

### v1.6.4 (2026-12-27)
- **Fix: no more false error after applying the bands.** The modem can take a moment to start using new bands, but we already checked after one second. We now wait for up to a minute. If the bands are still wrong after that, the log says whether the modem stored them but does not use them yet.
- Confirmed on a real Cloud Gateway Fiber with PostgreSQL and a U5G-Max on Odido NL: the modem was found at its new IP, the SSH key was reinstalled, and the bands were applied and verified as compliant.

### v1.6.3 (2026-12-27)
- **Updating now works in one go.** Menu option 6 downloaded the files by branch name. GitHub caches those for up to five minutes, so right after a release you could get the old version, or a mix of old and new files. We now download everything from one fixed commit and only install it when every file is complete. If anything fails, your current version stays in place.
- **After an update, the menu reopens by itself and checks the bands right away.** There is nothing left to start by hand.
- **A leftover lock no longer blocks the check.** If the power went out during a check, every later check thought another one was still running. A lock older than 20 minutes is now removed.

### v1.6.2 (2026-12-27)
- **PostgreSQL now works without any configuration.** The defaults are port `5434`, database `unifi-network`, OS user `postgres`, and the tables `config.device` and `config.setting`. This schema was worked out by volkermauel in [pull request #6](https://github.com/royrijpma/u5gmax-bandfix/pull/6), on a UDM Pro Max with UniFi OS 6.0.17 and Network 10.6.109. When the Network app runs in postgresql mode, we skip MongoDB. Older versions with MongoDB keep working.
- **Modem firmware 8:** when `uiwwand-ctl` gives no answer, we send the same command through `ubus`. When logging in with the SSH key still fails after `ssh-copy-id`, we also add the key to `/etc/dropbear/authorized_keys`. This also comes from pull request #6.
- **Reinstalling keeps the reboot schedule.** `install.sh` dropped the `REBOOT_*` lines from the config, which broke a scheduled reboot. `install.sh` now also keeps a local copy of the command, so `on-boot.sh` restores the same version after a firmware update.
- **`uninstall.sh` now really removes the SSH key from the modem.** The comparison missed keys that have a comment after them.

### v1.6.1 (2026-12-09)
- **Fix: the band check now reads the modem's live preference first.** `get-radio-pref` has two forms: without parameters it returns the modem's live selection preference, with `iccid` it returns a stored profile per SIM. That profile can look fine while a reboot or a controller config push has reset the live preference, which is exactly what this tool has to catch. On a fresh install, the `iccid` form also returned an empty list. `band-fix.sh` (fetch, fetch after WCDMA recovery, and verify) and "Show current band status" now read the parameter-less form first, and only fall back to the `iccid` form when that gives no usable answer. Reported and worked out by nicolasdesilles in pull request #3 (firmware 7.5.3). We also checked the live form on firmware 8.0.4 (UCG Fiber): it returns the same band lists, plus an extra `band` field with the old 2G/3G classes, which we do not use. We deliberately left out the part of that pull request that edits `/etc/uiwwand.json` on the modem with `sed -i`.

### v1.6.0 (2026-12-08)
- **Works again on newer UniFi versions that use PostgreSQL instead of MongoDB.** On a UCG Fiber with a recent Network app, for example, MongoDB no longer runs on port 27117 (`mongo` returns "Connection refused"), so every lookup of the modem IP and the SSH credentials failed. All scripts now share one helper, `u5gmax-db.sh`, which picks the database itself: MongoDB first, and PostgreSQL through `psql` when MongoDB does not answer. You configure the PostgreSQL connection in the config (`PG_PORT`, `PG_DB`, `PG_USER` or `PG_OS_USER`, optionally `PG_HOST`/`PG_PASSWORD`). If something is missing, the error message says exactly what. *(No longer needed since v1.6.2: the defaults work.)*
- **New command `u5gmax-bandfix dbinfo`** (also menu option 9): shows which database mode the Network app runs in and which PostgreSQL ports are listening, and tries to list the databases and tables on ports 5432 and 5434. Passwords are never shown.
- **The PostgreSQL queries were not verified yet in this version.** The default queries were a guess; v1.6.2 replaced them with working ones. You can override them with `PG_QUERY_MODEM_IP`, `PG_QUERY_SSH_USER` and `PG_QUERY_SSH_PASS`.
- **Clean fallback when the database is unreachable.** The scripts then use `last_ip.txt` and the `SSH_USER`/`SSH_PASS` from the config. The menu no longer says "Modem offline" when it is really the database that is unreachable; it shows "Database unavailable — modem IP not checked", and "(cached)" next to the IP.
- **IP recovery without a database (unconfirmed):** when SSH to the cached IP fails, `band-fix.sh` looks for the modem in the gateway's neighbour table (`ip neigh`): by MAC address (`MODEM_MAC` in the config, or the MAC we remembered from an earlier successful connection), or otherwise by trying an SSH login with our key on the neighbours. We only send a password to an address that was found by MAC address.
- `on-boot.sh` no longer waits ten minutes for a database that is not there, but waits until SSH answers on the cached IP. It also only looked for model `UMBBE630`; it now looks for any `UMBBE*` model.
- `install.sh` no longer requires `mongo`. When the database is unreachable, it uses the details from an earlier install or asks for them. Database and modem settings in the config are kept on a reinstall, and `SSH_PASS` is now written in single quotes.
- **Measured on a UCG Fiber (2026-12-08):** the Network process runs with `-Dunifi.active.db.mode=postgresql`, there is no MongoDB process any more, and PostgreSQL 14 (cluster `14/apps`) listens on 127.0.0.1 and ::1, ports 5432 and 5434.
- **Tip for a UCG Fiber with PostgreSQL:** set `MODEM_MAC='<modem mac>'` in `/data/u5gmax-bandfix/config`. The modem is then on a WAN port (for example `eth3`) with a /30 address from the ISP, which changes when the ISP assigns a new IP. With the MAC address we can find it again through `ip neigh`, even without a database.
- **New in the repo (development aid, not installed):** `simulator/capture.sh` collects the details of a real U5G-Max (read-only, redacted), and `simulator/sbc/` holds a first version of a U5G-Max imitation on a Linux SBC: a fake `uiwwand-ctl` and `uiconnmon-ctl`, `failover.sh` (GRE and NAT like the modem in failover mode) and tests. The inform/adoption part is still missing, so a controller does not adopt the fake modem yet. Creating the GRE tunnel itself has not been tested on real hardware yet.

### v1.5.3 (2026-10-20)
- **Auto-fix: the `Signal:` line no longer stays "unavailable" for the whole menu session.** It was fetched once at startup and cached, so a menu opened before the SSH key was restored kept showing "unavailable" although the modem worked. A failed fetch is now retried on every menu redraw (at most once per 30 s, only while failing), the summary is refetched after "Force band check", "Switch ISP profile", "Reinstall SSH key" and "Schedule reboot", and the menu follows a `SSH_USER` that `band-fix.sh` rewrote in the config.

### v1.5.2 (2026-10-19)
- **Fix: "Modem offline" while the modem is online (stale SSH credentials).** The config caches `SSH_USER`/`SSH_PASS` from install time. When UniFi changed the device SSH user/password, every hourly run failed at `ssh-copy-id failed (rc=5)` and the CLI reported "Modem offline", although the host key scan reached the modem. When SSH fails, `band-fix.sh` now re-reads the current user and password from UniFi (MongoDB), and if they differ it rewrites the config (single-quoted, mode 600) and retries the key reinstall with them. The password is never written to the log.

### v1.5.1 (2026-10-19)
- **Fix: the `Signal:` line in the menu header showed raw colour codes** (`\033[1;33munavailable\033[0m`) instead of coloured text. The summary string carries its colours as text, and the header printed it with `%s`; it now uses `%b` like the other coloured fields.

### v1.5.0 (2026-07-31)
- **Custom ISP profile** (install.sh option 3, or menu option 3 "Switch ISP profile"): pick any LTE/NR5G bands from an interactive checklist instead of being limited to the two built-in profiles — covers ISPs/countries not shipped with a preset (e.g. Spain, where the right bands depend on the carrier: Movistar/Vodafone/Orange don't all use the same set). Choices persist to config as `LTE_REQUIRED`/`NR5G_SA_REQUIRED`/`NR5G_NSA_REQUIRED` (only for `PROFILE="custom"` — built-in profiles still always derive their bands at runtime, never from a stale config value).

### v1.4.0 (2026-07-25)
- **Weekly reboot schedule** (menu option 8, third schedule type): reboot the U5G-Max on chosen day(s) of the week at a specific time, instead of only once or every 24h. Useful when the ISP's daily IP-renewal time drifts over time (e.g. Odido NL creeping ~10 minutes later per day) — a weekly reboot on a low-traffic day resets the renewal cycle without needing a reboot every single night. Day selection is comma-separated (e.g. `1,3,5` for Monday/Wednesday/Friday); restored automatically on boot like the daily schedule.

### v1.3.3 (2026-07-07)
- **Fix: interactive menu silently failed to start** (regression from v1.3.2). `refresh_signal_summary()`'s last statement was a bare `[ -z "$SIGNAL_SUMMARY" ] && SIGNAL_SUMMARY="..."` — under `set -e`, when the test was false (i.e. the fetch actually succeeded), that became the function's exit status, and a bare function call returning non-zero at the top level terminates the whole script. Replaced with a proper `if`/`fi` block, which always returns 0 regardless of which branch runs. Confirmed via `bash -x` trace on the actual UCG Fiber gateway: the live fetch worked correctly, the script just exited right after on that one line.

### v1.3.2 (2026-07-07)
- **Live serving band & signal in the CLI header**: a new `Signal:` line shows the modem's actual current LTE/NR5G band(s) and signal quality (e.g. `5G n78+n1, LTE B3 · 85% (Good)`), sourced from `get-radio-status` (fields previously unused: `mode`, `ca-lte`, `ca-nr`, `signal-percent`, `signal`). This is the band the modem is actually camping on right now, as distinct from the *allowed* band list shown by "Show current band status". Fetched once when the interactive menu starts (not on every redraw) to avoid adding cellular-link latency to every keypress.

### v1.3.1 (2026-07-03)
- **Odido NL profile: added LTE Band 32** (SDL, 1500 MHz carrier aggregation layer). `LTE_REQUIRED` is now `1,3,7,32,38`. No NR5G equivalent is required — `NR5G_SA_REQUIRED`/`NR5G_NSA_REQUIRED` remain `1,3,7,38,78`.

### v1.3.0 (2026-07-01)
- **Scheduled modem reboot** (menu option 8): schedule the U5G-Max to reboot at a specific time — once, every 24h, or weekly on chosen day(s). After the reboot, band-fix runs automatically. See [Scheduling a Modem Reboot](#scheduling-a-modem-reboot) for why this is useful.

### v1.2.0 (2026-06-24)
- **Multi-ISP profile support**: install.sh asks which ISP during setup; profile is stored in config and used by all scripts
- **Supported profiles**: Odido NL and Free Mobile FR
- **Automatic modem detection**: U5G-Max detected by `UMBBE*` model prefix — works for all hardware revisions
- **Switch ISP profile**: option 3 in the interactive menu, or `u5gmax-bandfix profile` from the shell
- **Backwards compatible**: existing installs without a profile in config default to Odido NL automatically

### v1.1.0 (2026-06-20)
- **Self-healing after modem reboot**: automatically rescans host key and reinstalls SSH key when modem tmpfs is wiped
- **IP change recovery**: polls MongoDB for updated IP when SSH fails, handles WAN IP changes on reboot
- **Interactive CLI** (`u5gmax-bandfix`): menu with force check, band status, profile switch, logs, key reinstall, update, uninstall
- **Band status with fix prompt**: option 2 detects non-compliant bands and offers to fix immediately
- **Auto-update**: option 6 downloads latest scripts from GitHub and exits cleanly
- **CLI auto-restore after firmware update**: `on-boot.sh` restores `/usr/local/sbin/u5gmax-bandfix` from local `/data/` copy if wiped by a UniFi OS update
- **WCDMA excluded via mode lock**: radio preference is forced to `5gnr,lte` — WCDMA/3G is disabled at the modem level, not just detected at runtime
- **WCDMA recovery**: detects 3G fallback and forces reregistration to 4G/5G (failsafe if modem ignores the mode lock)

### v1.0.0 (2026-06-16)
- Initial release: hourly cron enforcement of Odido NL band spec on UCG Fiber
- Automated install via MongoDB credential lookup
- SSH key-based auth, log rotation, singleton lock

---

## The Problem

ISPs that offer FWA (Fixed Wireless Access) over 5G publish a hardware specification that defines exactly which bands must be **active** and which must be permanently **disabled**. The U5G-Max supports band selection via `uiwwand-ctl` over SSH, but:

- The UniFi controller intentionally does not expose band steering or band locking options for the U5G-Max — Ubiquiti has stated this is by design, as band selection is considered a carrier-managed setting, not an end-user setting.
- On every adoption or reconfiguration event, the UniFi controller pushes a full radio config to the modem that resets all band selections back to default (all bands enabled). This happens silently in the background.
- The modem API (`uiwwand-ctl`) does support `set-radio-pref`, but this interface is undocumented and not exposed through the UniFi UI.
- Community requests for band locking in the UniFi forum have been open since 2022 without a committed fix.
- The U5G-Max runs on tmpfs — any config written to it is lost on reboot, and the `/etc/persistent/cfg/` partition has only ~100 bytes free — too small for scripts.

**Result**: every time the Cloud Gateway or U5G-Max reboots, all bands come back and your ISP connection stops working until the bands are manually reset.

## ISP Profiles

### Odido NL

| Radio | Required active bands | Must be disabled |
|-------|----------------------|-----------------|
| LTE (FDD) | B1, B3, B7 | B8, B20, B28 |
| LTE (TDD) | B38 | — |
| LTE (SDL) | B32 | — |
| NR5G SA/NSA (FDD) | n1, n3, n7 | n8, n20, n28 |
| NR5G SA/NSA (TDD) | n38, n78 | — |

*Source: [Odido 5G Internet hardware specificaties en voorwaarden](https://assets.odido.nl/x/f4aba6813e/5g-internet-hardware-specificaties-voorwaarden.pdf) (3GPP Release 16)*

> **Note (v1.3.1):** B32 (Supplemental Downlink, LTE carrier aggregation only) was added to the enforced LTE band set — confirmed usable on Odido NL as of 2026-07-03. It is not listed in the hardware-spec PDF above; verify against your own account/modem if you rely on this. No NR5G equivalent is enforced for B32.

### Free Mobile FR

| Radio | Required active bands | Must be disabled |
|-------|----------------------|-----------------|
| LTE (FDD) | B1, B3, B7, B8, B28 | B20, B38 |
| NR5G SA/NSA (FDD) | n1, n28 | n3, n7, n8, n20, n38 |
| NR5G SA/NSA (TDD) | n78 | — |

*Source: [Free Mobile France spectrum allocation](https://www.spectrum-tracker.com/France/Free-Mobile) (ARCEP licensed bands). No official FWA hardware spec document published by Free Mobile.*

### Custom

For any ISP/country not covered above, pick "Custom" during install (or via "Switch ISP profile" in the menu) and select the exact LTE/NR5G bands from an interactive checklist — or enter band numbers manually. Useful where the right bands depend on the carrier rather than the country (e.g. Spain: Movistar, Vodafone, and Orange don't all use the same set). The chosen bands are stored in config as `LTE_REQUIRED`/`NR5G_SA_REQUIRED`/`NR5G_NSA_REQUIRED` and enforced exactly like a built-in profile.

---

## WCDMA Recovery

Sometimes the U5G-Max gets stuck on 3G (WCDMA/UMTS) even when 4G/5G coverage is available. This happens after reboots or when the controller pushes a config reset that disrupts the active radio mode. u5gmax-bandfix detects this automatically via `get-radio-status` on every run. If WCDMA is detected, it sends a mode override (`5gnr,lte`) to kick the modem back to 4G/5G, waits 60 seconds for reregistration, then checks if it succeeded. If the modem is still on WCDMA after 60s, the band fix is skipped for that run and the cron will retry the next hour — this prevents hammering the modem with repeated resets. The event is logged as `"WCDMA detected — forcing reregistration"` in the log file.

## How it Works

u5gmax-bandfix runs as a cron job **on the Cloud Gateway** (not on the modem). Every hour it:

1. Looks up the current U5G-Max IP in the UniFi MongoDB database (the IP is a dynamic public 5G WAN address that changes on reboot)
2. Connects over SSH using a persistent key pair stored in `/data/`
3. Reads the current band config via `uiwwand-ctl`
4. Compares it against the ISP profile spec stored in config
5. If it doesn't match → applies the correct configuration
6. Verifies the result and logs everything to `/data/u5gmax-bandfix/band-fix.log`

```
Cloud Gateway (/data/ persistent)
│
├── id_ed25519         SSH private key
├── config             SSH user, ICCID, ISP profile + bands
├── band-fix.sh        Runs hourly via cron
└── band-fix.log       Audit log
         │
         │ SSH (key-based, no password)
         ▼
U5G-Max (any UMBBE* model — auto-detected)
│
└── uiwwand-ctl        Band configuration tool
```

The ICCID of the active SIM is required by `uiwwand-ctl set-radio-pref`. It's read live from the modem on every run and cached in config as a fallback.

## Tested Environment

| Component | Version |
|-----------|---------|
| Cloud Gateway Fiber firmware | v5.1.19 |
| U5G-Max firmware | 7.4.1.19032 |
| UniFi Network | 10.4.57 |
| ISP | Odido 5G Internet (FWA, NL) |

## Requirements

- UniFi Cloud Gateway (UDM Pro, UDM SE, or Cloud Gateway Fiber)
- U5G-Max (any `UMBBE*` model) adopted in UniFi Network — detected automatically
- SSH enabled in **UniFi Network → Settings → Advanced → SSH**
- `sshpass` available on the Cloud Gateway (for one-time key install)
- `python3` available on the Cloud Gateway (for JSON parsing)

## Installation

```bash
curl -sSL https://raw.githubusercontent.com/royrijpma/u5gmax-bandfix/main/install.sh | bash
```

Run as root on the Cloud Gateway. The installer will:

1. **Ask which ISP profile** to use (Odido NL, Free Mobile FR, or Custom — pick your own bands)
2. Read the SSH username and password from MongoDB (no manual input needed)
3. Detect the U5G-Max IP from MongoDB
4. Generate an SSH key pair at `/data/u5gmax-bandfix/id_ed25519`
5. Copy the public key to the U5G-Max (uses the MongoDB password — one time only)
6. Read the SIM ICCID from the modem and cache it
7. Install `/data/u5gmax-bandfix/band-fix.sh`
8. Create `/etc/cron.d/u5gmax-bandfix` (runs hourly)
9. Apply the fix immediately and show the result

### Local install (from cloned repo)

```bash
git clone https://github.com/royrijpma/u5gmax-bandfix
cd u5gmax-bandfix
bash install.sh
```

## Usage

After installation, type `u5gmax-bandfix` in the shell to open the interactive menu:

```
╔══════════════════════════════════════════════╗
║            u5gmax-bandfix  v1.2.0            ║
║   Odido NL — UniFi U5G-Max                   ║
╠══════════════════════════════════════════════╣
  U5G-Max IP:  178.x.x.x
  Cron:        active (hourly at :05)
  Last run:    2026-06-24 09:05:01
  Result:      ✓ Odido NL-compliant
╠══════════════════════════════════════════════╣
  1) Force band check now
  2) Show current band status
  3) Switch ISP profile
  4) Show logs
  5) Reinstall SSH key on U5G-Max
  6) Update to latest version
  7) Uninstall
  0) Exit
╚══════════════════════════════════════════════╝
```

You can also run commands directly from the shell without the menu:

```bash
u5gmax-bandfix check      # force band check
u5gmax-bandfix status     # show band status
u5gmax-bandfix profile    # switch ISP profile
u5gmax-bandfix logs       # show logs
u5gmax-bandfix update     # update to latest version
u5gmax-bandfix uninstall  # uninstall
u5gmax-bandfix dbinfo     # database info (MongoDB/PostgreSQL), see below
```

### Switching ISP profile

Use option 3 in the menu or `u5gmax-bandfix profile` from the shell. The profile selection updates the config and optionally runs a band check immediately.

### Self-healing after modem reboot

After a modem reboot, the U5G-Max loses its SSH keys and host keys (tmpfs). The tool recovers automatically:

1. **Cron** (band-fix.sh): detects SSH failure → rescans host key → reinstalls SSH key via sshpass → applies band fix
2. **CLI** (option 2): detects SSH failure → rescans host key → reinstalls SSH key → shows band status with option to fix immediately

If bands are non-compliant, option 2 asks:
```
Bands are non-compliant. Apply <ISP profile> fix now? [Y/n]
```

### Scheduling a Modem Reboot

**Menu option 8 — Schedule reboot** (once/daily since v1.3.0, weekly since v1.4.0)

Some FWA ISPs renew your public IP address every 24 hours at the exact time you first activated your connection. If you activated at 20:00, your IP changes every night at 20:00 — causing a 2–3 minute connection drop at that time, every day. Some ISPs (e.g. Odido NL) also let that renewal time *drift* by several minutes each day, so a fixed daily reboot slowly falls out of sync with it.

Three schedule types are available:

1. **Once** — reboot a single time, then the schedule removes itself automatically. No cleanup needed.
2. **Daily** — reboot every 24h at a fixed time. Resets the IP-renewal cycle to that time going forward.
3. **Weekly** — reboot on one or more chosen days of the week, at a fixed time. Useful when the renewal time drifts day by day (rather than staying fixed): instead of chasing the drift with a nightly reboot, a weekly reboot on a quiet day (e.g. Sunday night) periodically resyncs the renewal cycle without a reboot every single night.

For a weekly schedule, pick the day(s) from a list (Monday–Sunday), comma-separated for multiple days, e.g. `1,3,5` for Monday/Wednesday/Friday.

By scheduling the reboot just before or at a convenient low-traffic time (e.g. 04:00), the modem re-registers with the network at a moment you don't notice.

After the scheduled reboot, `reboot-modem.sh` automatically:
1. Waits for the modem to come back online (boot takes ~5 minutes)
2. Runs a band-fix to re-apply your ISP's band configuration

To schedule a reboot, use option 8 in the menu or:

```bash
u5gmax-bandfix reboot-schedule
```

The time you enter is in your **local system timezone** (shown on screen). Daily and weekly schedules survive a firmware update / reboot (restored automatically by `on-boot.sh`); a one-time schedule is not restored if the scheduled time has already passed.

### Newer UniFi versions with PostgreSQL

Newer versions of the Network app store the UniFi data in PostgreSQL instead of MongoDB. You can tell by `-Dunifi.active.db.mode=postgresql` in the `unifi` process; `mongo localhost:27117/ace` then returns "Connection refused".

Normally you do not have to configure anything. Check it with `u5gmax-bandfix dbinfo`: the modem IP and SSH user it found are at the bottom. Passwords are never shown.

If your gateway is different, you can override these values in `/data/u5gmax-bandfix/config`:

```bash
DB_BACKEND=auto          # auto (default), mongo, postgres or none
PG_PORT=5434
PG_DB=unifi-network
PG_OS_USER=postgres      # run psql as this OS user, or:
# PG_USER=...  PG_PASSWORD='...'  PG_HOST=127.0.0.1
# PSQL_BIN=/usr/lib/postgresql/14/bin/psql   # when psql is not in PATH
# PG_QUERY_MODEM_IP="SELECT ... LIMIT 1"     # also: PG_QUERY_SSH_USER, PG_QUERY_SSH_PASS
```

Each custom query must return exactly one value on the first line.

While the database does not work, u5gmax-bandfix keeps running with the last known IP (`last_ip.txt`) and the cached SSH credentials from the config. If the modem IP changes (it is a WAN address that can change), `band-fix.sh` looks for the modem in the gateway's neighbour table. That works best with the modem's MAC address in the config:

```bash
MODEM_MAC='xx:xx:xx:xx:xx:xx'   # MAC of the modem, shown by: ip neigh
MODEM_WAN_IFACE=eth3            # optional: only search on this interface
```

This neighbour fallback has not been tested on a real gateway yet (unconfirmed). If nothing works, you can also put the current IP in `/data/u5gmax-bandfix/last_ip.txt` yourself.

### Check logs

```bash
tail -f /data/u5gmax-bandfix/band-fix.log
```

### Run manually

```bash
/data/u5gmax-bandfix/band-fix.sh
```

### Verify band configuration on the modem

```bash
# From the Cloud Gateway
ICCID=$(grep ICCID_CACHE /data/u5gmax-bandfix/config | cut -d'"' -f2)
U5G_IP=$(mongo --quiet localhost:27117/ace --eval 'var d=db.device.findOne({model:/^UMBBE/}); print(d ? d.ip : "null")')
# mongo does not work on gateways with PostgreSQL; use the last known IP instead:
# U5G_IP=$(cat /data/u5gmax-bandfix/last_ip.txt)
SSH_USER=$(grep SSH_USER /data/u5gmax-bandfix/config | cut -d'"' -f2)
printf '{"method":"get-radio-pref","params":{"iccid":"%s"}}' "$ICCID" \
  | ssh -i /data/u5gmax-bandfix/id_ed25519 "${SSH_USER}@${U5G_IP}" uiwwand-ctl
```

Expected output (Odido NL-compliant):

```json
{"result":{"net_sel_pref":"automatic","mode":"5gnr,lte","lte_band":"1,3,7,32,38","nr5g_sa_band":"1,3,7,38,78","nr5g_nsa_band":"1,3,7,38,78"}}
```

## Uninstall

```bash
bash /data/u5gmax-bandfix/uninstall.sh
```

This removes the cron job, all files in `/data/u5gmax-bandfix/`, and the SSH key from the modem. It does **not** revert the band configuration — it will reset to "all" on the next modem reboot anyway.

## Security

- SSH uses ed25519 key-based auth only — no passwords used after install
- The MongoDB SSH password is cached in `/data/u5gmax-bandfix/config` (mode `600`, root-only) to enable self-healing after modem reboots without requiring MongoDB access
- All files in `/data/u5gmax-bandfix/` are root-only (chmod 600 for config and key)
- The fix only runs read/write over SSH — no arbitrary code execution on the modem
- All external input (SSH_USER from MongoDB, IP, ICCID) is strictly validated with regex before use — e.g., `SSH_USER` must match `^[a-zA-Z0-9_-]{1,32}$` or the script aborts
- All values retrieved from the modem are sanitized (stripped of non-printable characters) before logging or further processing
- Temporary files in `band-fix.sh` are created in `/data/u5gmax-bandfix/tmp/` (mode `700`, root-only); short-lived CLI tempfiles use `/tmp/` and are removed immediately after use
- `known_hosts` updates are atomic: written to a `.tmp` file and moved into place, eliminating race-condition risks
- Fully POSIX-compliant: avoids bash-specific constructs like `[[ =~ ]]` for compatibility with `/bin/sh`

## License

MIT — see [LICENSE](LICENSE)

## Built with AI

This tool was entirely vibe-coded with [Claude](https://claude.ai) — from architecture to debugging the UCG Fiber cron environment quirks. Every script, fix, and edge case was developed through conversation.

---

*Not affiliated with Ubiquiti, Odido, or Free Mobile. Use at your own risk.*  
*Band specifications: Odido 5G Internet hardware specificaties en voorwaarden · Free Mobile FWA documentation (3GPP Release 16).*
