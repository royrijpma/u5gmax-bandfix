# udm-bandfix Audit Report
> Date: 2026-06-16 15:36
> Model: gemma4:31b-cloud
> No Claude tokens used.
> Translated from Dutch.

---
## Security Audit

As a security auditor I analysed the scripts. Overall, this script is written very carefully for a Bash implementation; a lot of attention went into input validation and preventing classic shell injections.

There are still a few vulnerabilities, mainly related to the fact that the script runs as `root` and interacts with external data.

### 1. CRITICAL: Unsafe `sed` in-place edit (Command Injection)
In `band-fix.sh`, the ICCID in the config is updated with `sed -i "s/^ICCID_CACHE=.*/ICCID_CACHE=\"$ICCID\"/" "$CONFIG"`.
Although the `$ICCID` variable is validated beforehand with a regex (`^[0-9]{18,20}$`), this is a dangerous pattern. If the validation logic is ever relaxed or bypassed (e.g. by a mistake in an update), an attacker could gain full root access to the Cloud Gateway through the MongoDB database by putting shell metacharacters in the ICCID.
*   **Fix:** Use a temporary file or a tool like `jq` (if the config were JSON). Better still: use a delimiter that does not occur in the data, or rewrite the whole file through a heredoc.

### 2. HIGH: Potential Race Condition / Symlink Attack in `/data`
The script uses `$TMP_DIR` and fixed file names in `/data/udm-bandfix`. Because the script runs as root, a local user with limited rights (if present on the UDM) can try to place a symlink from `/data/udm-bandfix/tmp/known_hosts.tmp` to, for example, `/etc/shadow`. When the script runs `mv` or `printf`, root unintentionally overwrites system files.
*   **Fix:** Use `mktemp` for **all** temporary files (as already partly done in `install.sh`) instead of predictable names like `known_hosts.tmp`.

### 3. MEDIUM: Insecure `mongo --eval` (Injection risk)
The queries are run as: `mongo --eval "print(db.device.findOne({model:'UMBBE630'}).ip)"`.
Although the input is static here (`'UMBBE630'`), using `--eval` with double quotes in Bash is risky. If the query ever contained variables, this would be a direct injection point for JavaScript execution in the MongoDB shell.
*   **Fix:** Use a script file for the MongoDB query, or use the `--eval` option with single quotes `'` to prevent shell expansion.

### 4. MEDIUM: SSH Host Key Trust-on-First-Use (TOFU)
In `install.sh` and `band-fix.sh`, `ssh-keyscan` is used to fetch the host key and put it straight into `known_hosts`. This is a form of "blind trust". A Man-in-the-Middle (MitM) during the first scan can inject a malicious key, after which all further communication is encrypted with the attacker's key.
*   **Fix:** This is difficult in automation, but the right method is to verify the fingerprint manually or to push the modem's public key through a secure out-of-band method.

### 5. MEDIUM: Log Injection
The `strip_nonprintable` function removes non-printable characters, but may allow newlines (`\n`) and carriage returns (`\r`) (depending on the locale's `[:print:]` definition). An attacker who controls the ICCID or IP in MongoDB can generate "fake" log entries to mislead auditors.
*   **Fix:** Use `tr -d '\r\n'` explicitly in the `log()` function to guarantee that one log call always produces exactly one line in the file.

### 6. LOW: SSH Password in Memory (Keys)
Although `sshpass -f "$_PASS_FILE"` is used to keep the password out of the process list (`ps aux`), the password stays on disk in plaintext in a temp file for a few milliseconds. In a very strict environment this is a risk.
*   **Fix:** Use a named pipe (FIFO), or pass the password to `sshpass` directly through stdin if that is possible without a file.

### 7. LOW: Excessive Privileges
The script runs entirely as `root`. Root privilege is not strictly necessary for the whole process of running SSH commands and writing to `/data`.
*   **Fix:** Create a dedicated service user `udm-bandfix` that owns `/data/udm-bandfix`, and run the script as this user through cron.

### Summary of the Security Posture
| Risk | Score | Impact | Likelihood |
| :--- | :--- | :--- | :--- |
| `sed` Injection | **Critical** | Full Root Compromise | Low (due to validation) |
| Symlink Attack | **High** | System corruption/PrivEsc | Medium |
| MitM SSH Scan | **Medium** | Data Interception | Medium |
| Log Injection | **Low** | Audit Log Manipulation | Medium |

**Final verdict:** The author clearly knows about security (use of `set -euo pipefail`, `StrictHostKeyChecking=yes`, and regex validation). The most urgent action is replacing the `sed -i` edit with a safer method to guarantee "defense in depth".

---
## Code Audit

This is a very solid implementation. The author clearly took security (input validation, SSH hardening) and robustness (singleton lock, atomic updates) into account.

These are the most important findings for further professionalisation:

### 1. Portability: Bash-ism vs BusyBox/ash (HIGH)
**Finding:** The scripts use `#!/bin/bash` and Bash-specific features such as `[[` (implicitly through `grep` but also `source`), `set -euo pipefail`, and `<<<` (here-strings). Many UniFi environments/Cloud Gateways use BusyBox `ash`. If `/bin/bash` is not present, the scripts fail immediately.
**Refactor:**
* Check whether `bash` is present by default on the target platform. If not: use `#!/bin/sh` and replace `set -euo pipefail` with `set -eu`.
* Replace `while ... done <<< "$MISMATCHES"` with `echo "$MISMATCHES" | while read -r line; do ... done`.

### 2. MongoDB Dependency & Timeouts (MEDIUM)
**Finding:** The `mongo` CLI call has no timeout. If the MongoDB service hangs or responds slowly, the script (and possibly the cron job) blocks indefinitely.
**Refactor:** Use the `timeout` utility:
`U5G_IP=$(timeout 10s mongo --quiet ...)`

### 3. Idempotence: Config File Mutation (MEDIUM)
**Finding:** In `band-fix.sh`, the config file is modified with `sed -i` to update `ICCID_CACHE`. This is risky if the script crashes while writing, and it is unusual for a "runtime" script to permanently change its own configuration file.
**Refactor:** Store `ICCID_CACHE` in a separate file in `$DATA_DIR/cache_iccid` instead of mutating the main configuration.

### 4. Error Handling: Python JSON parsing (MEDIUM)
**Finding:** The Python snippets use `sys.argv[1]` for JSON input. With very large JSON output (although unlikely here), this can lead to "Argument list too long". In addition, the error handling in the Python blocks is limited to a `print` to stderr.
**Refactor:** Use `sys.stdin.read()` instead of `sys.argv[1]` and send the JSON through a pipe (`| python3 ...`).

### 5. Hardcoded MongoDB Port/Database (LOW)
**Finding:** `localhost:27117/ace` is hardcoded everywhere. Although this is standard for UniFi, it makes migration or updates to new versions harder.
**Refactor:** Move `MONGO_HOST="localhost:27117"` and `MONGO_DB="ace"` to the `config` file.

### 6. SSH Verbosity & Logging (LOW)
**Finding:** SSH errors are largely suppressed through `2>/dev/null`. With a real problem (e.g. "Permission denied" vs "Connection timeout"), the log is now too brief ("SSH failed").
**Refactor:** Redirect stderr to a temporary file or a variable at critical steps, so `die` can log the exact SSH error message.

### 7. Installation: `sshpass` Security (LOW)
**Finding:** Although a temp file is used for the password (which is good), `sshpass` remains an external package that works with plaintext in memory.
**Refactor:** Given the context of a Cloud Gateway this is acceptable, but a log message saying that `sshpass` is used for the initial setup is desirable.

### 8. On-boot race condition (LOW)
**Finding:** The `@reboot` cron starts `on-boot.sh`. There is a chance that the network or the MongoDB service is not fully initialised yet when the script starts.
**Refactor:** Make sure `on-boot.sh` has a retry loop with exponential back-off before it calls `band-fix.sh` for the first time.

---

**Final verdict:** The code is of very high quality. The most critical action is verifying the shell environment (`bash` vs `ash`). If `bash` is guaranteed to be present, the other points are mainly "polishing".

---
## QA / Edge Cases

As a QA engineer I analysed the scripts. The scripts are written very robustly (with `set -euo pipefail`, input validation and singleton locks), but there are some critical weaknesses in the interaction between the Cloud Gateway (CGW) and the modem.

Here is the analysis of the edge cases:

---

### 1. Modem reboot halfway through a fix
*   **What happens:** The SSH connection is dropped abruptly. Because `set -e` is active, the script immediately calls `die` as soon as the SSH session fails while sending the payload or verifying.
*   **Handled?** Partly. The `LOCK_DIR` is cleaned up neatly through `trap`, but the modem may be left in an inconsistent state (although unlikely with a reboot).
*   **Severity:** **MEDIUM**. The fix fails this time, but the next cron job (an hour later) repairs it.
*   **Fix:** Add a retry mechanism around the `ssh` calls in `band-fix.sh`, or accept that the hourly cron solves this.

### 2. Modem firmware change (get-radio-pref format)
*   **What happens:** The Python parser in `check_compliance` expects specific JSON keys (`lte_band`, etc.). If the firmware changes the output to, for example, `lte_bands` (plural) or a different structure, Python throws a `KeyError`.
*   **Handled?** Yes. The `try...except` block in the Python section catches this and logs the raw input to `stderr`, after which the script stops through `sys.exit(1)`.
*   **Severity:** **MEDIUM**. The fix stops working until the script is updated.
*   **Fix:** Implement "soft-fail" logging where the script reports a "Firmware Version Mismatch" instead of a generic Parse Error.

### 3. ICCID changes (SIM swap)
*   **What happens:** The script fetches the ICCID live through `get-sim-state`. If it differs from `ICCID_CACHE`, the script updates the config file and uses the new ICCID for the band fix.
*   **Handled?** **Yes, excellently.** This is a strong point of the design.
*   **Severity:** **LOW**.
*   **Fix:** No action needed.

### 4. MongoDB temporarily down
*   **What happens:** The `mongo --quiet ...` call fails. Because the script uses `set -e` and the output is checked for `null` or empty, the script immediately calls `die`.
*   **Handled?** Yes, the script stops safely.
*   **Severity:** **MEDIUM**. The band fix does not run.
*   **Fix:** Store the last known IP address in `$LAST_IP_FILE` and use it as a fallback when MongoDB is unreachable, instead of calling `die` straight away.

### 5. Crontab disappears after a CGW firmware update
*   **What happens:** UniFi updates often overwrite `/etc/cron.d/`. The hourly job disappears.
*   **Handled?** Partly. `install.sh` installs a `@reboot` job. If `/etc/cron.d/` is wiped completely, everything is gone. If only the hourly job goes, the `@reboot` job may stay active (if it is in another file or survives).
*   **Severity:** **HIGH**. The band fix stops permanently without the user noticing.
*   **Fix:** `on-boot.sh` should contain a check: *"Does the hourly cron job still exist? If not, add it to /etc/cron.d/udm-bandfix again"*.

### 6. SSH key on the modem disappears (firmware wipe)
*   **What happens:** `ssh $SSH_OPTS ... "exit 0"` fails. The script logs a WARNING and does an `exit 0`.
*   **Handled?** Yes, the script does not crash and does not block the lock.
*   **Severity:** **MEDIUM**. The fix no longer works. The user has to run `install.sh` again manually.
*   **Fix:** Automate the recovery. If SSH fails, try to push the public key again (through a secure method) with `sshpass` (this requires the password to be in the config, which is a security risk).

### 7. /data/ volume full (logs)
*   **What happens:** `rotate_log` limits the log to 512KB. However, if the disk is *completely* full, `mkdir -p "$TMP_DIR"` or writing the `.lock` fails.
*   **Handled?** The log rotation prevents the script *itself* from filling the disk. But if other processes fill the disk, the script fails.
*   **Severity:** **LOW**.
*   **Fix:** Use `mktemp` in `/tmp` (ramdisk) for temporary JSON files instead of `/data/udm-bandfix/tmp` to reduce write failures on the flash storage.

### 8. Concurrency (two cron jobs at once)
*   **What happens:** The second instance tries to run `mkdir "$LOCK_DIR"`. This fails because the directory already exists.
*   **Handled?** **Yes, perfectly.** The `mkdir` action is atomic in Linux.
*   **Severity:** **LOW**.
*   **Fix:** No action needed.

### 9. sshpass not available on the CGW
*   **What happens:** Only relevant during `install.sh`. The script tries `apt-get install -y sshpass`. If this fails (e.g. no internet), the script calls `die`.
*   **Handled?** Yes.
*   **Severity:** **LOW** (only happens during installation).
*   **Fix:** No action needed.

### 10. MongoDB query returns 'null' (device not adopted)
*   **What happens:** `U5G_IP` becomes `"null"`. The check `[ "$U5G_IP" = "null" ]` triggers and the script runs `die`.
*   **Handled?** Yes.
*   **Severity:** **MEDIUM**. The script stops.
*   **Fix:** No action needed, since the modem cannot be managed through the CGW without adoption anyway.

---

### Summarised Advice for the Developer:
The biggest risks are **firmware updates of the CGW (cron loss)** and **MongoDB downtime**.

**Priority 1:** Update `on-boot.sh` so it restores the `/etc/cron.d/udm-bandfix` file when it is missing.
**Priority 2:** Implement an IP fallback in `band-fix.sh` so it does not depend on MongoDB on every run (use `$LAST_IP_FILE`).
**Priority 3:** Move `$TMP_DIR` to `/tmp` to limit wear of the flash storage and prevent crashes when the `/data` partition is full.

---
## Summary

Here is the concise summary of the audit report for **udm-bandfix**:

### Summary
The script is of high quality, robustly written and shows a lot of attention to input validation and error handling. The overall security posture is good, but there are risks because the script runs as `root` and depends on external data and MongoDB. The main points for improvement are "defense in depth" (preventing privilege escalation), portability (Bash vs. Ash) and persistence after firmware updates.

**Total findings per severity:**
*   **Critical:** 1 (Command Injection through `sed`)
*   **High:** 2 (Symlink attack, Bash portability)
*   **Medium:** 7 (MongoDB injection, MitM SSH, Log injection, timeouts, etc.)
*   **Low:** 6 (SSH passwords in memory, excessive privileges, etc.)

### Top 3 critical actions for the author:
1.  **Secure the config update:** Replace the unsafe `sed -i` edit with a safer method (such as a temporary file or heredoc) to prevent full root compromise through command injection.
2.  **Guarantee persistence:** Update `on-boot.sh` to automatically restore the hourly cron job in `/etc/cron.d/udm-bandfix` when it has disappeared after a firmware update of the Cloud Gateway.
3.  **Verify the shell environment:** Check whether `/bin/bash` is guaranteed to be present on the target platform; if not, refactor the script to `#!/bin/sh` (BusyBox/ash) to prevent immediate crashes.
