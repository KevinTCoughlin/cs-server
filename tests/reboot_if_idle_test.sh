#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Regression tests for ops/cs-reboot-if-idle: CLI argument handling,
# fail-closed player count parsing, and SIGPIPE-safe ss listener inspection.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

REBOOT="${ROOT}/ops/cs-reboot-if-idle"
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

STUBS="${WORK}/stubs"
mkdir -p "${STUBS}" "${WORK}/listen" "${WORK}/answers"

cat > "${STUBS}/ss" <<'EOF'
#!/bin/bash
query="${!#}"
port="${query##*:}"
if [[ -f "${LISTEN_DIR}/${port}.fail" ]]; then
    printf 'ss: permission denied\n' >&2
    exit 1
fi
if [[ -f "${LISTEN_DIR}/${port}.large" ]]; then
    # Emit >128 KiB to trigger SIGPIPE when a downstream reader closes early.
    i=0
    while ((i < 4000)); do
        printf 'UNCONN 0 0 0.0.0.0:%s 0.0.0.0:* padding-line-%04d\n' "${port}" "${i}"
        i=$((i + 1))
    done
    exit 0
fi
if [[ -f "${LISTEN_DIR}/${port}" ]]; then
    printf 'UNCONN 0 0 0.0.0.0:%s\n' "${port}"
fi
EOF

cat > "${STUBS}/cs-players" <<'EOF'
#!/bin/bash
port="$2"
if [[ -f "${ANSWER_DIR}/${port}.unknown" ]]; then
    printf 'unknown (timeout)\n' >&2
    exit 2
fi
if [[ ! -f "${ANSWER_DIR}/${port}" ]]; then
    printf 'unknown (no answer)\n' >&2
    exit 2
fi
cat "${ANSWER_DIR}/${port}"
EOF

cat > "${STUBS}/who" <<'EOF'
#!/bin/bash
exit 0
EOF

cat > "${STUBS}/logger" <<'EOF'
#!/bin/bash
exit 0
EOF

cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${REBOOT_CALLS}"
EOF

chmod +x "${STUBS}/"*

run_reboot() {
    : > "${WORK}/calls"
    set +e
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${WORK}" \
        LISTEN_DIR="${WORK}/listen" ANSWER_DIR="${WORK}/answers" \
        REBOOT_CALLS="${WORK}/calls" \
        CS_PLAYERS="${STUBS}/cs-players" \
        CS_REBOOT_REQUIRED_FILE="${WORK}/reboot-required" \
        CS_REBOOT_PORTS="27015" \
        CS_IDLE_SAMPLE_GAP=0 \
        bash "${REBOOT}" "$@" 2>&1)
    status=$?
    set -e
}

touch "${WORK}/reboot-required"
touch "${WORK}/listen/27015"
printf 'humans=0 players=0 bots=0\n' > "${WORK}/answers/27015"

# 1) --help prints usage and never reboots.
run_reboot --help
assert_eq "--help exits 0" 0 "${status}"
assert_contains "--help shows usage" "${output}" "Usage:"
assert_eq "--help does not reboot" "" "$(cat "${WORK}/calls")"

# 2) Unknown flags (e.g. a typo like --dryrun) exit non-zero and never reboot.
run_reboot --dryrun
if [[ "${status}" -eq 0 ]]; then
    fail "unknown option --dryrun should exit non-zero, got 0: ${output}"
fi
assert_contains "unknown option reports error" "${output}" "unknown option"
assert_eq "unknown option does not reboot" "" "$(cat "${WORK}/calls")"

# 3) Empty stdout with exit 0 from cs-players must fail closed (not reboot).
: > "${WORK}/answers/27015"
run_reboot
assert_eq "empty cs-players output exits 0 safely" 0 "${status}"
assert_contains "empty cs-players output logs malformed" "${output}" "not rebooting"
assert_eq "empty cs-players output does not reboot" "" "$(cat "${WORK}/calls")"

# 4) Missing humans= prefix or leading-zero octal count must fail closed.
printf 'players=3 bots=0\n' > "${WORK}/answers/27015"
run_reboot
assert_eq "missing humans= exits 0 safely" 0 "${status}"
assert_eq "missing humans= does not reboot" "" "$(cat "${WORK}/calls")"

printf 'humans=08 players=8 bots=0\n' > "${WORK}/answers/27015"
run_reboot
assert_eq "leading-zero humans=08 exits 0 safely" 0 "${status}"
assert_eq "leading-zero humans=08 does not reboot" "" "$(cat "${WORK}/calls")"

# 5) Large ss output must not trigger pipefail SIGPIPE and skip the port check.
rm -f "${WORK}/listen/27015"
touch "${WORK}/listen/27015.large"
printf 'humans=2 players=2 bots=0\n' > "${WORK}/answers/27015"
run_reboot
assert_eq "large ss output with humans exits 0" 0 "${status}"
assert_contains "large ss output still detects humans" "${output}" "2 human player(s); not rebooting"
assert_eq "large ss output with humans does not reboot" "" "$(cat "${WORK}/calls")"

# 6) ss failure must fail closed (not treat the port as closed and reboot).
rm -f "${WORK}/listen/27015.large"
touch "${WORK}/listen/27015.fail"
printf 'humans=2 players=2 bots=0\n' > "${WORK}/answers/27015"
run_reboot
assert_eq "ss failure exits 0 safely" 0 "${status}"
assert_contains "ss failure logs refusal" "${output}" "not rebooting"
assert_eq "ss failure does not reboot" "" "$(cat "${WORK}/calls")"

# 7) Valid idle server still reboots when not --dry-run, and skips on --dry-run.
rm -f "${WORK}/listen/27015.fail"
touch "${WORK}/listen/27015"
printf 'humans=0 players=8 bots=8\n' > "${WORK}/answers/27015"
run_reboot --dry-run
assert_eq "valid idle --dry-run exits 0" 0 "${status}"
assert_contains "valid idle --dry-run logs decision" "${output}" "would reboot (dry run)"
assert_eq "valid idle --dry-run does not reboot" "" "$(cat "${WORK}/calls")"

run_reboot
assert_eq "valid idle reboot exits 0" 0 "${status}"
assert_eq "valid idle reboot calls systemctl reboot" "reboot" "$(cat "${WORK}/calls")"

printf 'reboot_if_idle_test: ok\n'
