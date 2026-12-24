#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Regression tests for ops/sandbox/audit/cs-exec-check: ausearch --start
# argument splitting, corrupted state-file recovery, and auditctl PID sync.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

SCRIPT="${ROOT}/ops/sandbox/audit/cs-exec-check"
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

STUBS="${WORK}/stubs"
STATE="${WORK}/state"
mkdir -p "${STUBS}" "${STATE}"

# Deterministic date stub that mimics GNU `date +%s` and `date -d @<epoch> +<fmt>`,
# rejecting malformed @<epoch> the way GNU date does so this test runs identically
# on Linux and macOS.
cat > "${STUBS}/date" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "+%s" ]]; then
    printf '%s\n' "${FAKE_NOW:-1700000100}"
    exit 0
fi
if [[ "${1:-}" == "-d" ]]; then
    spec="${2:-}"
    fmt="${3:-}"
    if [[ ! "${spec}" =~ ^@[0-9]+$ ]]; then
        printf "date: invalid date '%s'\n" "${spec}" >&2
        exit 1
    fi
    epoch="${spec#@}"
    fmt="${fmt#+}"
    # Format deterministically in UTC via python3.
    exec python3 -c '
import datetime, sys
dt = datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc)
print(dt.strftime(sys.argv[2]))
' "${epoch}" "${fmt}"
fi
printf 'date: unexpected args: %s\n' "$*" >&2
exit 1
EOF

# ausearch stub enforcing the real ausearch 4.x CLI contract:
# `--start <MM/DD/YY> <HH:MM:SS>` must be two separate argv tokens.
cat > "${STUBS}/ausearch" <<'EOF'
#!/bin/bash
key=""
start_date=""
start_time=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --input-logs | -i)
            shift
            ;;
        -k)
            key="${2:-}"
            shift 2
            ;;
        --start)
            start_date="${2:-}"
            start_time="${3:-}"
            if [[ ! "${start_date}" =~ ^[0-9]{2}/[0-9]{2}/[0-9]{2}$ ]] ||
               [[ ! "${start_time}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
                printf 'Invalid start time (%s). Hour, Minute, and Second are required.\n' "${start_date}" >&2
                exit 1
            fi
            shift 3
            ;;
        *)
            printf 'ausearch: unexpected arg: %s\n' "$1" >&2
            exit 1
            ;;
    esac
done
printf '%s|%s|%s\n' "${key}" "${start_date}" "${start_time}" >> "${AUSEARCH_LOG}"
if [[ "${key}" == "cs_hlds_exec" ]]; then
    printf '%s\n' '----'
    printf '%s\n' 'type=SYSCALL msg=audit(11/14/23 22:13:20.123:42) : arch=x86_64 syscall=execve success=yes exit=0 ppid=1234 pid=5678 comm=sh exe=/usr/bin/dash key=cs_hlds_exec '
    exit 0
fi
printf '<no matches>\n' >&2
exit 1
EOF

cat > "${STUBS}/pgrep" <<'EOF'
#!/bin/bash
if [[ -f "${PIDS_FILE}" ]]; then
    cat "${PIDS_FILE}"
fi
EOF

cat > "${STUBS}/auditctl" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "-l" ]]; then
    if [[ -f "${RULES_FILE}" ]]; then
        cat "${RULES_FILE}"
    fi
    exit 0
fi
printf '%s\n' "$*" >> "${AUDITCTL_LOG}"
EOF

cat > "${STUBS}/logger" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${LOGGER_LOG}"
EOF

chmod +x "${STUBS}/"*

run_check() {
    : > "${WORK}/ausearch.log"
    : > "${WORK}/auditctl.log"
    : > "${WORK}/logger.log"
    set +e
    output=$(env -i PATH="${STUBS}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" \
        CS_EXEC_CHECK_STATE="${STATE}" \
        FAKE_NOW="${FAKE_NOW:-1700000100}" \
        AUSEARCH_LOG="${WORK}/ausearch.log" \
        AUDITCTL_LOG="${WORK}/auditctl.log" \
        LOGGER_LOG="${WORK}/logger.log" \
        PIDS_FILE="${WORK}/pids" \
        RULES_FILE="${WORK}/rules" \
        bash "${SCRIPT}" 2>&1)
    status=$?
    set -e
}

assert_alert() {
    local label="$1" log="$2" key="$3"
    if [[ ! "${log}" =~ WARNING:[[:space:]]*1\ unexpected\ exec\ event\(s\)\ in\ a\ game\ container\ \(audit\ key\ ${key}\): ]]; then
        fail "${label}: expected alert for ${key}, got: ${log}"
    fi
}

# 1) Normal run with a saved timestamp passes separate date and time tokens
# to ausearch --start and emits the alert via logger.
printf '1700000000\n' > "${STATE}/last"
printf '1234\n' > "${WORK}/pids"
printf '%s\n' '-a always,exit -F arch=b64 -S execve,execveat -F ppid=999 -F key=cs_hlds_exec' > "${WORK}/rules"
run_check
assert_eq "normal run exits 0" "0" "${status}"
assert_eq "normal run emits no errors" "" "${output}"
assert_contains "ausearch got separate MM/DD/YY and HH:MM:SS for cs_hlds_exec" \
    "$(cat "${WORK}/ausearch.log")" "cs_hlds_exec|11/14/23|22:13:20"
assert_contains "ausearch got separate MM/DD/YY and HH:MM:SS for cs_container_exec_fail" \
    "$(cat "${WORK}/ausearch.log")" "cs_container_exec_fail|11/14/23|22:13:20"
assert_alert "unexpected exec event logged as alert" "$(cat "${WORK}/logger.log")" "cs_hlds_exec"
assert_contains "stale ppid rule deleted" "$(cat "${WORK}/auditctl.log")" "-d always,exit -F arch=b64 -S execve,execveat -F ppid=999 -k cs_hlds_exec"
assert_contains "current ppid rule added" "$(cat "${WORK}/auditctl.log")" "-a always,exit -F arch=b64 -S execve,execveat -F ppid=1234 -k cs_hlds_exec"
assert_eq "state timestamp updated" "1700000100" "$(cat "${STATE}/last")"

# 2) Empty or corrupted state file falls back to now - 120 instead of passing
# a blank epoch to date -d and missing alerts.
: > "${STATE}/last"
printf '%s\n' '-a always,exit -F arch=b64 -S execve,execveat -F ppid=1234 -F key=cs_hlds_exec' > "${WORK}/rules"
FAKE_NOW=1700000120 run_check
assert_eq "empty state file exits 0" "0" "${status}"
assert_contains "empty state file falls back to now - 120" \
    "$(cat "${WORK}/ausearch.log")" "cs_hlds_exec|11/14/23|22:13:20"
assert_alert "empty state file still logs exec alert" "$(cat "${WORK}/logger.log")" "cs_hlds_exec"

printf 'corrupted\n' > "${STATE}/last"
FAKE_NOW=1700000120 run_check
assert_eq "corrupted state file exits 0" "0" "${status}"
assert_contains "corrupted state file falls back to now - 120" \
    "$(cat "${WORK}/ausearch.log")" "cs_hlds_exec|11/14/23|22:13:20"
assert_alert "corrupted state file still logs exec alert" "$(cat "${WORK}/logger.log")" "cs_hlds_exec"

printf 'exec check tests passed\n'
