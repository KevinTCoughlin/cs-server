#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# ops/sandbox: drop-ins, egress placeholders, exec alerts, and an apply that
# does not restart a server twice or while people are playing. No live host.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

game=$(cat "${ROOT}/ops/sandbox/quadlet/50-sandbox-game.conf")
side=$(cat "${ROOT}/ops/sandbox/quadlet/50-sandbox-fastdl.conf")
nft=$(cat "${ROOT}/ops/sandbox/firewall/cs-server-egress.nft")
rules=$(cat "${ROOT}/ops/sandbox/audit/55-cs-sandbox.rules")
apply=$(cat "${ROOT}/ops/sandbox/apply-sandbox.sh")
unit=$(cat "${ROOT}/quadlet/scoutzknivez.container")
move=$(cat "${ROOT}/quadlet/cs-server-movement.container")
installer=$(cat "${ROOT}/install.sh")
boot=$(cat "${ROOT}/ops/bootstrap-vps.sh")

assert_contains "game drop-in resets Tmpfs" "${game}" $'Tmpfs=\nTmpfs=/tmp:rw,noexec,nosuid,nodev,size=64m'
assert_contains "game drop-in keeps shm writable and noexec" "${game}" "Tmpfs=/dev/shm:rw,noexec,nosuid,nodev,size=64m"
assert_contains "game drop-in makes extra tmpfs read-only" "${game}" "ReadOnlyTmpfs=false"
assert_contains "game drop-in caps pids" "${game}" "PidsLimit=128"
assert_contains "fastdl drop-in is noexec" "${side}" "Tmpfs=/tmp:rw,noexec,nosuid,nodev,size=16m"
assert_contains "fastdl drop-in caps pids" "${side}" "PidsLimit=128"
assert_contains "egress keeps the uid placeholder" "${nft}" "define cs_uid = @CS_UID@"
assert_contains "egress keeps the host placeholder" "${nft}" "define host_ip = @HOST_IP@"
assert_contains "egress keeps the resolver placeholder" "${nft}" "define resolvers = { @RESOLVERS@ }"
assert_contains "egress keeps the github placeholder" "${nft}" "elements = { @GITHUB_GIT_V4@ }"
assert_contains "egress covers the test server port" "${nft}" "define game_ports = 27015-27017"
assert_not_contains "apply does not rewrite bootstrap audit rules" "${apply}" "50-cs-hardening.rules"
assert_contains "sandbox rules key failed execs" "${rules}" "-k cs_container_exec_fail"
assert_contains "sandbox rules name the container uid placeholder" "${rules}" "uid=@CS_CONTAINER_UID@"
assert_contains "exec check is installed by the apply script" "${apply}" "cs-exec-check"
[[ -x "${ROOT}/ops/sandbox/apply-sandbox.sh" ]] || fail "apply-sandbox.sh is not executable"
[[ -x "${ROOT}/ops/sandbox/audit/cs-exec-check" ]] || fail "cs-exec-check is not executable"

assert_contains "quadlet stop timeout" "${unit}" "StopTimeout=45"
assert_contains "movement stop timeout" "${move}" "StopTimeout=45"
assert_contains "installer stop timeout" "${installer}" "StopTimeout=45"
assert_contains "quadlet state volume is noexec" "${unit}" "Volume=cs-server-state:/hlds/state:noexec"
assert_contains "movement state volume is noexec" "${move}" "Volume=cs-server-state-movement:/hlds/state:noexec"
assert_contains "installer state volume is noexec" "${installer}" "Volume=\${STATE_VOLUME}:/hlds/state:noexec"
assert_contains "bootstrap offers --sandbox" "${boot}" "--sandbox"
assert_contains "bootstrap calls the apply script" "${boot}" "sandbox/apply-sandbox.sh"
assert_not_contains "state volume is not read-only" "${unit}" ":/hlds/state:ro"

# Rendered rules have no placeholders and load as a check (-c), when nft can.
rendered="${WORK}/egress.nft"
sed -e 's|@CS_UID@|1000|g' -e 's|@HOST_IP@|203.0.113.10|g' \
    -e 's|@RESOLVERS@|203.0.113.1, 203.0.113.2|g' \
    -e 's|@GITHUB_GIT_V4@|192.0.2.0/24|g' \
    "${ROOT}/ops/sandbox/firewall/cs-server-egress.nft" > "${rendered}"
rendered_text=$(cat "${rendered}")
assert_contains "rendered uid" "${rendered_text}" "define cs_uid = 1000"
assert_not_contains "rendered file has no placeholder" "${rendered_text}" "@CS_UID@"
assert_not_contains "rendered file has no host placeholder" "${rendered_text}" "@HOST_IP@"
# nft -c still opens a netlink socket. A bare run on a GitHub runner fails with
# "Operation not permitted"; the firewall tests use a private network namespace.
if command -v nft >/dev/null 2>&1; then
    nft_err=""
    nft_ok=1
    if command -v unshare >/dev/null 2>&1 && nft_err=$(unshare -rn nft -c -f "${rendered}" 2>&1); then
        nft_ok=0
    elif sudo -n true 2>/dev/null && nft_err=$(sudo -n unshare -n nft -c -f "${rendered}" 2>&1); then
        nft_ok=0
    elif nft_err=$(nft -c -f "${rendered}" 2>&1); then
        nft_ok=0
    elif [[ "${nft_err}" == *"Operation not permitted"* || "${nft_err}" == *"unshare:"* ]]; then
        printf 'nft -c skipped: %s\n' "${nft_err}"
        nft_ok=0
    fi
    [[ "${nft_ok}" -eq 0 ]] || fail "rendered egress rules failed nft -c: ${nft_err}"
fi

# --- apply-sandbox.sh against a throwaway root ------------------------------

command -v python3 >/dev/null 2>&1 || fail "python3 is required"

STUBS="${WORK}/stubs"
ENABLED="${WORK}/enabled"
ANSWERS="${WORK}/answers"
LOG="${WORK}/cmd.log"
NFTLOG="${WORK}/nft.log"
LOADED="${WORK}/loaded"
Q="${WORK}/home/.config/containers/systemd"
mkdir -p "${STUBS}" "${ENABLED}" "${ANSWERS}" "${Q}" "${WORK}/home/.config/cs-server"

cat > "${Q}/scoutzknivez.container" <<'EOF'
[Container]
PublishPort=27015:27015/udp
Environment=PORT=27015
EOF
cat > "${Q}/cs-fastdl.container" <<'EOF'
[Container]
PodmanArgs=--entrypoint /fastdl.sh
PublishPort=27080:27080/tcp
EOF
printf '%s\n' '{"git":["192.0.2.0/24","2001:db8::/32"]}' > "${WORK}/meta.json"
printf 'humans=0 players=0 bots=0 map=de_dust2\n' > "${ANSWERS}/27015"

cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${LOG}"
if [[ "${1:-}" == "--user" ]]; then
    shift
fi
cmd="${1:-}"
shift || true
case "${cmd}" in
    is-enabled)
        [[ -f "${ENABLED}/${!#}" ]]
        ;;
    enable)
        mkdir -p "${ENABLED}"
        touch "${ENABLED}/${!#}"
        ;;
    *)
        exit 0
        ;;
esac
EOF
cat > "${STUBS}/nft" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${NFTLOG}"
if [[ "${1:-}" == "-c" ]]; then
    exit 0
fi
if [[ "${1:-}" == "-f" ]]; then
    touch "${LOADED}"
    exit 0
fi
if [[ "${1:-}" == "list" && "${2:-}" == "table" ]]; then
    [[ -f "${LOADED}" ]]
    exit
fi
exit 0
EOF
cat > "${STUBS}/systemd-run" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${LOG}"
exit 0
EOF
cat > "${STUBS}/augenrules" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${LOG}"
exit 0
EOF
cat > "${STUBS}/auditctl" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "${STUBS}/quadlet" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${LOG}"
exit 0
EOF
cat > "${STUBS}/cs-players" <<'EOF'
#!/bin/bash
port="${2:-}"
if [[ -f "${ANSWERS}/${port}" ]]; then
    cat "${ANSWERS}/${port}"
    exit 0
fi
printf 'unknown\n' >&2
exit 2
EOF
if ! command -v flock >/dev/null 2>&1; then
    cat > "${STUBS}/flock" <<'EOF'
#!/bin/bash
exit 0
EOF
fi
chmod +x "${STUBS}/"*

run_apply() {
    : > "${LOG}"
    : > "${NFTLOG}"
    set +e
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" \
        LOG="${LOG}" NFTLOG="${NFTLOG}" LOADED="${LOADED}" ENABLED="${ENABLED}" \
        ANSWERS="${ANSWERS}" \
        CS_SANDBOX_ROOT="${WORK}/root" \
        CS_USER=cs CS_UID=1000 CS_HOME="${WORK}/home" CS_SUBUID=100000 \
        CS_HOST_IP=203.0.113.10 CS_RESOLVERS="203.0.113.1, 203.0.113.2" \
        CS_QUADLET_DIR="${Q}" CS_PLAYERS="${STUBS}/cs-players" \
        CS_NFT="${STUBS}/nft" CS_QUADLET_BIN="${STUBS}/quadlet" \
        CS_GITHUB_META_FILE="${WORK}/meta.json" CS_IDLE_SAMPLE_GAP=0 \
        CS_MAINTENANCE_LOCK="${WORK}/lock" \
        bash "${ROOT}/ops/sandbox/apply-sandbox.sh" "$@" 2>&1)
    status=$?
    set -e
}

run_apply
[[ "${status}" -eq 0 ]] || fail "first apply failed: ${output}"
assert_contains "first apply restarts the idle game" "$(cat "${LOG}")" "restart scoutzknivez.service"
assert_contains "first apply restarts fastdl when the game is idle" "$(cat "${LOG}")" "restart cs-fastdl.service"
grep -q '^-f ' "${NFTLOG}" || fail "first apply did not load egress: $(cat "${NFTLOG}")"
assert_contains "first apply arms the revert" "$(cat "${LOG}")" "cs-egress-autorevert"
drop=$(cat "${Q}/scoutzknivez.container.d/50-sandbox.conf")
assert_eq "installed game drop-in matches the repo" \
    "$(cat "${ROOT}/ops/sandbox/quadlet/50-sandbox-game.conf")" "${drop}"
side_drop=$(cat "${Q}/cs-fastdl.container.d/50-sandbox.conf")
assert_eq "installed fastdl drop-in matches the repo" \
    "$(cat "${ROOT}/ops/sandbox/quadlet/50-sandbox-fastdl.conf")" "${side_drop}"
egress=$(cat "${WORK}/root/etc/cs-server/egress.nft")
assert_contains "egress file has the uid" "${egress}" "define cs_uid = 1000"
assert_contains "egress file has the documentation address" "${egress}" "203.0.113.10"
assert_contains "egress file has the github range" "${egress}" "192.0.2.0/24"
assert_not_contains "egress file dropped the placeholder" "${egress}" "@GITHUB_GIT_V4@"
audit_rules=$(cat "${WORK}/root/etc/audit/rules.d/55-cs-sandbox.rules")
assert_contains "audit uid is subuid base plus image uid" "${audit_rules}" "uid=110000"
assert_not_contains "audit file dropped the placeholder" "${audit_rules}" "@CS_CONTAINER_UID@"

run_apply
[[ "${status}" -eq 0 ]] || fail "second apply failed: ${output}"
assert_contains "second apply says the drop-in is unchanged" "${output}" "unchanged scoutzknivez drop-in"
assert_contains "second apply says egress is unchanged" "${output}" "egress unchanged"
assert_contains "second apply does not restart" "${output}" "not restarting"
assert_not_contains "second apply does not restart a unit" "$(cat "${LOG}")" "restart "
assert_not_contains "second apply does not arm a revert" "$(cat "${LOG}")" "cs-egress-autorevert"
if grep -q '^-f ' "${NFTLOG}"; then
    fail "second apply reloaded nft: $(cat "${NFTLOG}")"
fi

printf 'humans=2 players=2 bots=0 map=de_dust2\n' > "${ANSWERS}/27015"
rm -f "${Q}/scoutzknivez.container.d/50-sandbox.conf" "${Q}/cs-fastdl.container.d/50-sandbox.conf"
run_apply
[[ "${status}" -eq 0 ]] || fail "busy apply failed: ${output}"
assert_contains "players block the restart" "${output}" "not restarting"
assert_not_contains "players mean no restart command" "$(cat "${LOG}")" "restart "
assert_contains "the drop-in is still installed" \
    "$(cat "${Q}/scoutzknivez.container.d/50-sandbox.conf")" "PidsLimit=128"

# When the maintenance lock is busy, apply-sandbox must not overwrite the
# installed egress rules or arm the 5-minute revert timer against them.
BUSY_STUBS="${WORK}/busy-stubs"
mkdir -p "${BUSY_STUBS}"
cp "${STUBS}/"* "${BUSY_STUBS}/"
cat > "${BUSY_STUBS}/flock" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "${BUSY_STUBS}/flock"
BUSY_ROOT="${WORK}/busy-root"
BUSY_EGRESS="${BUSY_ROOT}/etc/cs-server/egress.nft"
mkdir -p "$(dirname "${BUSY_EGRESS}")"
printf '# existing egress rules\n' > "${BUSY_EGRESS}"
: > "${LOG}"
: > "${NFTLOG}"
set +e
busy_out=$(env -i PATH="${BUSY_STUBS}:/usr/bin:/bin" \
    LOG="${LOG}" NFTLOG="${NFTLOG}" LOADED="${LOADED}" ENABLED="${ENABLED}" \
    ANSWERS="${ANSWERS}" \
    CS_SANDBOX_ROOT="${BUSY_ROOT}" \
    CS_USER=cs CS_UID=1000 CS_HOME="${WORK}/home" CS_SUBUID=100000 \
    CS_HOST_IP=203.0.113.10 CS_RESOLVERS="203.0.113.1, 203.0.113.2" \
    CS_QUADLET_DIR="${Q}" CS_PLAYERS="${BUSY_STUBS}/cs-players" \
    CS_NFT="${BUSY_STUBS}/nft" CS_QUADLET_BIN="${BUSY_STUBS}/quadlet" \
    CS_GITHUB_META_FILE="${WORK}/meta.json" CS_IDLE_SAMPLE_GAP=0 \
    CS_MAINTENANCE_LOCK="${WORK}/busy.lock" \
    bash "${ROOT}/ops/sandbox/apply-sandbox.sh" --skip-audit 2>&1)
busy_status=$?
set -e
[[ "${busy_status}" -ne 0 ]] || fail "locked apply unexpectedly succeeded: ${busy_out}"
assert_contains "locked apply reports busy lock" "${busy_out}" "maintenance lock busy"
assert_not_contains "locked apply must not arm autorevert" "$(cat "${LOG}")" "cs-egress-autorevert"
assert_eq "locked apply preserves existing egress.nft" "# existing egress rules" "$(cat "${BUSY_EGRESS}")"
if grep -q '^-f ' "${NFTLOG}"; then
    fail "locked apply loaded nft despite busy lock: $(cat "${NFTLOG}")"
fi

# When nft -f fails after arming the revert timer, apply-sandbox stops the timer
# so the existing firewall table is not deleted five minutes later.
FAILNFT_STUBS="${WORK}/failnft-stubs"
mkdir -p "${FAILNFT_STUBS}"
cp "${STUBS}/"* "${FAILNFT_STUBS}/"
cat > "${FAILNFT_STUBS}/nft" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${NFTLOG}"
if [[ "${1:-}" == "-f" ]]; then
    exit 1
fi
exit 0
EOF
chmod +x "${FAILNFT_STUBS}/nft"
FAILNFT_ROOT="${WORK}/failnft-root"
: > "${LOG}"
: > "${NFTLOG}"
set +e
failnft_out=$(env -i PATH="${FAILNFT_STUBS}:/usr/bin:/bin" \
    LOG="${LOG}" NFTLOG="${NFTLOG}" LOADED="${LOADED}" ENABLED="${ENABLED}" \
    ANSWERS="${ANSWERS}" \
    CS_SANDBOX_ROOT="${FAILNFT_ROOT}" \
    CS_USER=cs CS_UID=1000 CS_HOME="${WORK}/home" CS_SUBUID=100000 \
    CS_HOST_IP=203.0.113.10 CS_RESOLVERS="203.0.113.1, 203.0.113.2" \
    CS_QUADLET_DIR="${Q}" CS_PLAYERS="${FAILNFT_STUBS}/cs-players" \
    CS_NFT="${FAILNFT_STUBS}/nft" CS_QUADLET_BIN="${FAILNFT_STUBS}/quadlet" \
    CS_GITHUB_META_FILE="${WORK}/meta.json" CS_IDLE_SAMPLE_GAP=0 \
    CS_MAINTENANCE_LOCK="${WORK}/failnft.lock" \
    bash "${ROOT}/ops/sandbox/apply-sandbox.sh" --skip-audit 2>&1)
failnft_status=$?
set -e
[[ "${failnft_status}" -ne 0 ]] || fail "failed nft load unexpectedly succeeded: ${failnft_out}"
assert_contains "failed nft load stops autorevert timer" "$(cat "${LOG}")" "stop cs-egress-autorevert.timer"

# Dry-run writes nothing new.
DRYQ="${WORK}/dry-quadlet"
mkdir -p "${DRYQ}"
printf '[Container]\nPublishPort=27015:27015/udp\n' > "${DRYQ}/scoutzknivez.container"
output=$(env -i PATH="${STUBS}:/usr/bin:/bin" \
    LOG="${LOG}" NFTLOG="${NFTLOG}" LOADED="${LOADED}" ENABLED="${ENABLED}" \
    ANSWERS="${ANSWERS}" \
    CS_SANDBOX_ROOT="${WORK}/dry-root" \
    CS_USER=cs CS_UID=1000 CS_HOME="${WORK}/home" CS_SUBUID=100000 \
    CS_HOST_IP=203.0.113.10 CS_RESOLVERS="203.0.113.1" \
    CS_QUADLET_DIR="${DRYQ}" CS_PLAYERS="${STUBS}/cs-players" \
    CS_NFT="${STUBS}/nft" CS_QUADLET_BIN="${STUBS}/quadlet" \
    CS_GITHUB_META_FILE="${WORK}/meta.json" CS_IDLE_SAMPLE_GAP=0 \
    CS_MAINTENANCE_LOCK="${WORK}/dry.lock" \
    bash "${ROOT}/ops/sandbox/apply-sandbox.sh" --dry-run 2>&1)
status=$?
[[ "${status}" -eq 0 ]] || fail "dry-run failed: ${output}"
[[ ! -e "${DRYQ}/scoutzknivez.container.d" ]] || fail "dry-run wrote a drop-in"
assert_contains "dry-run names the drop-in" "${output}" "would install"

# Bootstrap: an existing test Quadlet is added to update.units, once.
HOME_CS="${WORK}/cs"
mkdir -p "${HOME_CS}/.config/cs-server" "${HOME_CS}/.config/containers/systemd"
printf 'scoutzknivez 27015\n' > "${HOME_CS}/.config/cs-server/update.units"
printf '[Container]\nPublishPort=27017:27017/udp\n' \
    > "${HOME_CS}/.config/containers/systemd/cs-server-test.container"
hook_out=$(env -i PATH="/usr/bin:/bin" \
    CS_BOOTSTRAP_CALL=install_test_units_line \
    CS_DEPLOY_HOME="${HOME_CS}" \
    CS_UPDATE_UNITS_FILE="${HOME_CS}/.config/cs-server/update.units" \
    CS_TEST=0 \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1)
assert_contains "existing test unit is tracked" "${hook_out}" "cs-server-test follows main"
assert_contains "stable line is not rewritten, only warned" "${hook_out}" "channel=release"
units_text=$(cat "${HOME_CS}/.config/cs-server/update.units")
assert_contains "units gain the test line" "${units_text}" "cs-server-test 27017 channel=main"
assert_contains "stable line stays" "${units_text}" "scoutzknivez 27015"
env -i PATH="/usr/bin:/bin" \
    CS_BOOTSTRAP_CALL=install_test_units_line \
    CS_DEPLOY_HOME="${HOME_CS}" \
    CS_UPDATE_UNITS_FILE="${HOME_CS}/.config/cs-server/update.units" \
    CS_TEST=0 \
    bash "${ROOT}/ops/bootstrap-vps.sh" >/dev/null
count=$(grep -c '^cs-server-test ' "${HOME_CS}/.config/cs-server/update.units")
assert_eq "the test line is not duplicated" "1" "${count}"

# A host with no test unit and no --test-server is left alone.
plain="${WORK}/plain"
mkdir -p "${plain}/.config/cs-server"
printf 'scoutzknivez 27015\n' > "${plain}/.config/cs-server/update.units"
env -i PATH="/usr/bin:/bin" \
    CS_BOOTSTRAP_CALL=install_test_units_line \
    CS_DEPLOY_HOME="${plain}" \
    CS_UPDATE_UNITS_FILE="${plain}/.config/cs-server/update.units" \
    CS_TEST=0 \
    bash "${ROOT}/ops/bootstrap-vps.sh" >/dev/null
assert_eq "no test unit means no new line" "scoutzknivez 27015" \
    "$(cat "${plain}/.config/cs-server/update.units")"

os="${WORK}/os-release"
printf 'ID=debian\nVERSION_ID="13"\n' > "${os}"
plan=$(env -i PATH="/usr/bin:/bin" CS_OS_RELEASE="${os}" CS_SSH_PORT=22 \
    bash "${ROOT}/ops/bootstrap-vps.sh" --user cstest --sandbox --dry-run 2>&1)
assert_contains "dry-run plans the sandbox" "${plan}" "Sandbox: Quadlet drop-ins"
bad=$(env -i PATH="/usr/bin:/bin" CS_SANDBOX=2 bash "${ROOT}/ops/bootstrap-vps.sh" --dry-run 2>&1 || true)
assert_contains "bad sandbox flag is rejected" "${bad}" "Invalid CS_SANDBOX"

printf 'sandbox tests passed\n'
