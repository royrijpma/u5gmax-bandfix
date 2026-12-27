#!/bin/bash
# udm-audit.sh — Code audit agent for udm-bandfix
# Runs entirely through Ollama — no Claude tokens.
#
# Usage:
#   ./udm-audit.sh              # all audits
#   ./udm-audit.sh --security   # security only
#   ./udm-audit.sh --code       # code quality only
#   ./udm-audit.sh --qa         # QA / edge cases only

set -euo pipefail

MODEL="gemma4:31b-cloud"
OLLAMA_URL="http://localhost:11434/api/generate"
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPORT_FILE="$PROJECT_DIR/audit-report-$(date +%Y-%m-%d).md"

RUN_ALL=true
RUN_SECURITY=false; RUN_CODE=false; RUN_QA=false

for arg in "$@"; do
    RUN_ALL=false
    case "$arg" in
        --security) RUN_SECURITY=true ;;
        --code)     RUN_CODE=true ;;
        --qa)       RUN_QA=true ;;
        --all)      RUN_ALL=true ;;
    esac
done

if $RUN_ALL; then
    RUN_SECURITY=true; RUN_CODE=true; RUN_QA=true
fi

# ── Helpers ───────────────────────────────────────────────────────────────────
ask_ollama() {
    local model="$1"
    local prompt="$2"
    local tmpfile
    tmpfile=$(mktemp /tmp/udm-audit-XXXXXX.json)

    python3 - "$tmpfile" "$model" "$prompt" << 'PYEOF'
import json, sys
tmpfile = sys.argv[1]
model   = sys.argv[2]
prompt  = sys.argv[3]
payload = {
    "model": model,
    "prompt": prompt,
    "stream": True,
    "options": {"num_ctx": 16384}
}
with open(tmpfile, 'w') as f:
    json.dump(payload, f)
PYEOF

    curl -s --max-time 300 "$OLLAMA_URL" \
        -H "Content-Type: application/json" \
        -d @"$tmpfile" | python3 -c "
import sys, json
for line in sys.stdin:
    line = line.strip()
    if line:
        try:
            d = json.loads(line)
            if 'response' in d:
                print(d['response'], end='', flush=True)
        except: pass
print()
"
    rm -f "$tmpfile"
}

read_file() {
    local f="$1"
    if [ -f "$f" ]; then
        echo "=== $(basename "$f") ==="
        cat "$f"
        echo ""
    fi
}

section() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "🔍 $1"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ── Report header ─────────────────────────────────────────────────────────────
{
echo "# udm-bandfix Audit Report"
echo "> Date: $(date '+%Y-%m-%d %H:%M')"
echo "> Model: $MODEL"
echo "> No Claude tokens used."
echo ""
echo "---"
} > "$REPORT_FILE"

echo "📋 udm-bandfix Audit Agent"
echo "   Model:  $MODEL"
echo "   Report: $REPORT_FILE"
echo ""

# Load the scripts once
BAND_FIX=$(read_file "$PROJECT_DIR/src/band-fix.sh")
INSTALL=$(read_file "$PROJECT_DIR/install.sh")
UNINSTALL=$(read_file "$PROJECT_DIR/uninstall.sh")
ALL_CODE="$BAND_FIX
$INSTALL
$UNINSTALL"

# ── Security Audit ────────────────────────────────────────────────────────────
if $RUN_SECURITY; then
    section "Security Audit"

    PROMPT="You are a security auditor specialised in shell scripts and embedded Linux.
Analyse the following bash scripts of udm-bandfix — a tool that manages band settings on a UniFi U5G-Max modem over SSH. Answer in English.

Context:
- Runs as root on a UniFi Cloud Gateway
- Connects to the U5G-Max modem over SSH (key-based)
- Reads credentials (SSH user/password) from a local MongoDB
- The ICCID of the SIM is cached in a config file

Look for:
- Command injection risks (variables in SSH commands, mongo --eval, printf)
- Credential handling (is the SSH password ever logged or stored?)
- SSH key security (permissions, StrictHostKeyChecking)
- Privilege escalation (runs as root, which attack surfaces?)
- Log injection (can a malicious IP/ICCID pollute the log?)
- Race conditions in PID file handling
- Insecure temp files

CODE:
$ALL_CODE

Give at most 10 findings as: CRITICAL / HIGH / MEDIUM / LOW with an explanation and a concrete fix."

    echo "## Security Audit" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    RESULT=$(ask_ollama "$MODEL" "$PROMPT")
    echo "$RESULT"
    echo "$RESULT" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    echo "---" >> "$REPORT_FILE"
fi

# ── Code Audit ────────────────────────────────────────────────────────────────
if $RUN_CODE; then
    section "Code Audit"

    PROMPT="You are a bash/shell script expert. Do a thorough code review of these scripts. Answer in English.

Context: udm-bandfix — manages LTE/NR5G band settings on a UniFi U5G-Max modem over SSH from a Cloud Gateway.

Look for:
- Bash best practices: quoting, set -euo pipefail, shellcheck issues
- Error handling: are all exit codes checked?
- Robustness: what if mongo does not respond, SSH fails, or uiwwand-ctl returns an unexpected format?
- Portability: does it work on BusyBox/ash when bash is not available?
- Idempotence: is it safe to run several times?
- Hardcoded values that would be better in the config
- Logging quality: is it clear what went wrong on an error?
- Unnecessary or missing steps in install.sh

CODE:
$ALL_CODE

Give at most 8 findings with severity (HIGH/MEDIUM/LOW) and a concrete refactoring suggestion."

    echo "## Code Audit" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    RESULT=$(ask_ollama "$MODEL" "$PROMPT")
    echo "$RESULT"
    echo "$RESULT" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    echo "---" >> "$REPORT_FILE"
fi

# ── QA / Edge Cases ───────────────────────────────────────────────────────────
if $RUN_QA; then
    section "QA / Edge Cases"

    PROMPT="You are a QA engineer who tests edge cases for embedded Linux shell scripts. Answer in English.

Context: udm-bandfix runs every hour as a cron job on a UniFi Cloud Gateway.
It connects to a U5G-Max 5G modem over SSH to enforce band settings.

Analyse the following scripts for:
- What happens when the modem reboots halfway through a fix?
- What if the U5G-Max has different firmware that formats get-radio-pref differently?
- What if the ICCID changes (e.g. after a SIM swap)?
- What if MongoDB is temporarily down?
- What if the crontab disappears after a firmware update of the Cloud Gateway?
- What if the SSH key on the modem disappears (firmware update wipes /root/.ssh/)?
- What if the /data/ volume fills up with logs?
- Concurrency: two cron jobs running at the same time?
- What if sshpass is not available on the Cloud Gateway?
- What if the MongoDB query returns 'null' (device not adopted)?

CODE:
$ALL_CODE

For each scenario, give: what goes wrong, whether the script already handles it, and the recommended fix.
Severity: HIGH (user has no internet) / MEDIUM (fix fails silently) / LOW (cosmetic)."

    echo "## QA / Edge Cases" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    RESULT=$(ask_ollama "$MODEL" "$PROMPT")
    echo "$RESULT"
    echo "$RESULT" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"
    echo "---" >> "$REPORT_FILE"
fi

# ── Summary ──────────────────────────────────────────────────────────────
section "Summary"

REPORT_CONTENT=$(cat "$REPORT_FILE")
SUMMARY_PROMPT="Write a concise summary in English (max 200 words) of this audit report for udm-bandfix.
Give: total findings per severity, and the top 3 most critical actions the author must take.

REPORT:
$REPORT_CONTENT"

echo "## Summary" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"
SUMMARY=$(ask_ollama "$MODEL" "$SUMMARY_PROMPT")
echo "$SUMMARY"
echo "$SUMMARY" >> "$REPORT_FILE"

echo ""
echo "✅ Audit done. Report: $REPORT_FILE"
