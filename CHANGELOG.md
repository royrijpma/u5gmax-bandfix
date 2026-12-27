# Changelog

## v1.7.0 (2026-12-27)
- **Bands are now checked every 5 minutes instead of every hour.** After a modem reboot or a controller reset, the right bands are back much sooner. Set `CHECK_INTERVAL_MIN` in the config to change it (1-59 minutes, or `60` for once an hour). Existing installs switch over by themselves after the update. The configurable interval comes from nicolasdesilles in pull request #3.
- **No repeated radio resets.** If a fix does not work, or the modem stays on 3G, the script waits an hour before it tries again. A check from the menu always tries.
- **Free Mobile FR: LTE band 20 is now allowed.** It is needed in less populated areas, where the French operators share one network. Reported and submitted by mccob (issue #4, pull request #5).
- **Fix: running `install.sh` from its own install directory no longer stops** on copying a file onto itself. Found by volkermauel in pull request #6.
- **Shorter log:** a check that finds everything in order now writes one line instead of eight.

## v1.6.4 (2026-12-27)
- **Fix: no more false error after applying the bands.** The modem can take a moment to start using new bands, but we already checked after one second. We now wait for up to a minute. If the bands are still wrong after that, the log says whether the modem stored them but does not use them yet.
- Confirmed on a real Cloud Gateway Fiber with PostgreSQL and a U5G-Max on Odido NL: the modem was found at its new IP, the SSH key was reinstalled, and the bands were applied and verified as compliant.

## v1.6.3 (2026-12-27)
- **Updating now works in one go.** Menu option 6 downloaded the files by branch name. GitHub caches those for up to five minutes, so right after a release you could get the old version, or a mix of old and new files. We now download everything from one fixed commit and only install it when every file is complete. If anything fails, your current version stays in place.
- **After an update, the menu reopens by itself and checks the bands right away.** There is nothing left to start by hand.
- **A leftover lock no longer blocks the check.** If the power went out during a check, every later check thought another one was still running. A lock older than 20 minutes is now removed.

## v1.6.2 (2026-12-27)
- **PostgreSQL now works without any configuration.** The defaults are port `5434`, database `unifi-network`, OS user `postgres`, and the tables `config.device` and `config.setting`. This schema was worked out by volkermauel in [pull request #6](https://github.com/royrijpma/u5gmax-bandfix/pull/6), on a UDM Pro Max with UniFi OS 6.0.17 and Network 10.6.109. When the Network app runs in postgresql mode, we skip MongoDB. Older versions with MongoDB keep working.
- **Modem firmware 8:** when `uiwwand-ctl` gives no answer, we send the same command through `ubus`. When logging in with the SSH key still fails after `ssh-copy-id`, we also add the key to `/etc/dropbear/authorized_keys`. This also comes from pull request #6.
- **Reinstalling keeps the reboot schedule.** `install.sh` dropped the `REBOOT_*` lines from the config, which broke a scheduled reboot. `install.sh` now also keeps a local copy of the command, so `on-boot.sh` restores the same version after a firmware update.
- **`uninstall.sh` now really removes the SSH key from the modem.** The comparison missed keys that have a comment after them.

## v1.6.1 (2026-12-09)
- **Fix: the band check now reads the modem's live preference first.** `get-radio-pref` has two forms: without parameters it returns the modem's live selection preference, with `iccid` it returns a stored profile per SIM. That profile can look fine while a reboot or a controller config push has reset the live preference, which is exactly what this tool has to catch. On a fresh install, the `iccid` form also returned an empty list. `band-fix.sh` (fetch, fetch after WCDMA recovery, and verify) and "Show current band status" now read the parameter-less form first, and only fall back to the `iccid` form when that gives no usable answer. Reported and worked out by nicolasdesilles in pull request #3 (firmware 7.5.3). We also checked the live form on firmware 8.0.4 (UCG Fiber): it returns the same band lists, plus an extra `band` field with the old 2G/3G classes, which we do not use. We deliberately left out the part of that pull request that edits `/etc/uiwwand.json` on the modem with `sed -i`.

## v1.6.0 (2026-12-08)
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

## v1.5.3 (2026-10-20)
- **Auto-fix: the `Signal:` line no longer stays "unavailable" for the whole menu session.** It was fetched once at startup and cached, so a menu opened before the SSH key was restored kept showing "unavailable" although the modem worked. A failed fetch is now retried on every menu redraw (at most once per 30 s, only while failing), the summary is refetched after "Force band check", "Switch ISP profile", "Reinstall SSH key" and "Schedule reboot", and the menu follows a `SSH_USER` that `band-fix.sh` rewrote in the config.

## v1.5.2 (2026-10-19)
- **Fix: "Modem offline" while the modem is online (stale SSH credentials).** The config caches `SSH_USER`/`SSH_PASS` from install time. When UniFi changed the device SSH user/password, every hourly run failed at `ssh-copy-id failed (rc=5)` and the CLI reported "Modem offline", although the host key scan reached the modem. When SSH fails, `band-fix.sh` now re-reads the current user and password from UniFi (MongoDB), and if they differ it rewrites the config (single-quoted, mode 600) and retries the key reinstall with them. The password is never written to the log.

## v1.5.1 (2026-10-19)
- **Fix: the `Signal:` line in the menu header showed raw colour codes** (`\033[1;33munavailable\033[0m`) instead of coloured text. The summary string carries its colours as text, and the header printed it with `%s`; it now uses `%b` like the other coloured fields.

## v1.5.0 (2026-07-31)
- **Custom ISP profile** (install.sh option 3, or menu option 3 "Switch ISP profile"): pick any LTE/NR5G bands from an interactive checklist instead of being limited to the two built-in profiles — covers ISPs/countries not shipped with a preset (e.g. Spain, where the right bands depend on the carrier: Movistar/Vodafone/Orange don't all use the same set). Choices persist to config as `LTE_REQUIRED`/`NR5G_SA_REQUIRED`/`NR5G_NSA_REQUIRED` (only for `PROFILE="custom"` — built-in profiles still always derive their bands at runtime, never from a stale config value).

## v1.4.0 (2026-07-25)
- **Weekly reboot schedule** (menu option 8, third schedule type): reboot the U5G-Max on chosen day(s) of the week at a specific time, instead of only once or every 24h. Useful when the ISP's daily IP-renewal time drifts over time (e.g. Odido NL creeping ~10 minutes later per day) — a weekly reboot on a low-traffic day resets the renewal cycle without needing a reboot every single night. Day selection is comma-separated (e.g. `1,3,5` for Monday/Wednesday/Friday); restored automatically on boot like the daily schedule.

## v1.3.3 (2026-07-07)
- **Fix: interactive menu silently failed to start** (regression from v1.3.2). `refresh_signal_summary()`'s last statement was a bare `[ -z "$SIGNAL_SUMMARY" ] && SIGNAL_SUMMARY="..."` — under `set -e`, when the test was false (i.e. the fetch actually succeeded), that became the function's exit status, and a bare function call returning non-zero at the top level terminates the whole script. Replaced with a proper `if`/`fi` block, which always returns 0 regardless of which branch runs. Confirmed via `bash -x` trace on the actual UCG Fiber gateway: the live fetch worked correctly, the script just exited right after on that one line.

## v1.3.2 (2026-07-07)
- **Live serving band & signal in the CLI header**: a new `Signal:` line shows the modem's actual current LTE/NR5G band(s) and signal quality (e.g. `5G n78+n1, LTE B3 · 85% (Good)`), sourced from `get-radio-status` (fields previously unused: `mode`, `ca-lte`, `ca-nr`, `signal-percent`, `signal`). This is the band the modem is actually camping on right now, as distinct from the *allowed* band list shown by "Show current band status". Fetched once when the interactive menu starts (not on every redraw) to avoid adding cellular-link latency to every keypress.

## v1.3.1 (2026-07-03)
- **Odido NL profile: added LTE Band 32** (SDL, 1500 MHz carrier aggregation layer). `LTE_REQUIRED` is now `1,3,7,32,38`. No NR5G equivalent is required — `NR5G_SA_REQUIRED`/`NR5G_NSA_REQUIRED` remain `1,3,7,38,78`.

## v1.3.0 (2026-07-01)
- **Scheduled modem reboot** (menu option 8): schedule the U5G-Max to reboot at a specific time — once, every 24h, or weekly on chosen day(s). After the reboot, band-fix runs automatically. See [Scheduling a Modem Reboot](README.md#scheduling-a-modem-reboot) for why this is useful.

## v1.2.0 (2026-06-24)
- **Multi-ISP profile support**: install.sh asks which ISP during setup; profile is stored in config and used by all scripts
- **Supported profiles**: Odido NL and Free Mobile FR
- **Automatic modem detection**: U5G-Max detected by `UMBBE*` model prefix — works for all hardware revisions
- **Switch ISP profile**: option 3 in the interactive menu, or `u5gmax-bandfix profile` from the shell
- **Backwards compatible**: existing installs without a profile in config default to Odido NL automatically

## v1.1.0 (2026-06-20)
- **Self-healing after modem reboot**: automatically rescans host key and reinstalls SSH key when modem tmpfs is wiped
- **IP change recovery**: polls MongoDB for updated IP when SSH fails, handles WAN IP changes on reboot
- **Interactive CLI** (`u5gmax-bandfix`): menu with force check, band status, profile switch, logs, key reinstall, update, uninstall
- **Band status with fix prompt**: option 2 detects non-compliant bands and offers to fix immediately
- **Auto-update**: option 6 downloads latest scripts from GitHub and exits cleanly
- **CLI auto-restore after firmware update**: `on-boot.sh` restores `/usr/local/sbin/u5gmax-bandfix` from local `/data/` copy if wiped by a UniFi OS update
- **WCDMA excluded via mode lock**: radio preference is forced to `5gnr,lte` — WCDMA/3G is disabled at the modem level, not just detected at runtime
- **WCDMA recovery**: detects 3G fallback and forces reregistration to 4G/5G (failsafe if modem ignores the mode lock)

## v1.0.0 (2026-06-16)
- Initial release: hourly cron enforcement of Odido NL band spec on UCG Fiber
- Automated install via MongoDB credential lookup
- SSH key-based auth, log rotation, singleton lock
