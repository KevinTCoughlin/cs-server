#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# VPS hardening helpers: A2S human counts, the idle reboot decision, the
# off-site upload command, the sshd drop-in that has to beat a later
# provider file, and the fail2ban jail files. No server is installed.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
peer_pid=""
cleanup() {
    if [[ -n "${peer_pid}" ]]; then
        kill "${peer_pid}" 2>/dev/null || true
        wait "${peer_pid}" 2>/dev/null || true
    fi
    rm -rf "${WORK}"
}
trap cleanup EXIT

# --- Checked-in files -------------------------------------------------------

dropin=$(cat "${ROOT}/ops/ssh/00-cs-server.conf")
assert_contains "drop-in is named for first match" "${dropin}" "Named 00-"
assert_contains "drop-in keeps root keys" "${dropin}" "PermitRootLogin prohibit-password"
assert_contains "drop-in turns passwords off" "${dropin}" "PasswordAuthentication no"
assert_contains "drop-in turns keyboard-interactive off" "${dropin}" "KbdInteractiveAuthentication no"
assert_contains "drop-in limits auth tries" "${dropin}" "MaxAuthTries 3"
assert_contains "drop-in shortens the grace time" "${dropin}" "LoginGraceTime 30"
assert_contains "drop-in turns X11 off" "${dropin}" "X11Forwarding no"
assert_contains "drop-in turns agent forwarding off" "${dropin}" "AllowAgentForwarding no"
assert_not_contains "bootstrap no longer installs a 99- drop-in" \
    "$(grep -n 'sshd_config.d/99-cs-server.conf' "${ROOT}/ops/bootstrap-vps.sh" || true)" \
    "cat > "

sysctl=$(cat "${ROOT}/ops/sysctl/61-cs-hardening.conf")
assert_contains "sysctl drops redirects" "${sysctl}" "net.ipv4.conf.all.send_redirects = 0"
assert_contains "sysctl drops ipv6 redirects" "${sysctl}" "net.ipv6.conf.default.accept_redirects = 0"
assert_contains "sysctl drops source routing" "${sysctl}" "net.ipv4.conf.default.accept_source_route = 0"
assert_contains "sysctl sets ptrace scope" "${sysctl}" "kernel.yama.ptrace_scope = 1"
assert_contains "sysctl hardens bpf jit" "${sysctl}" "net.core.bpf_jit_harden = 2"
if grep -Eq '^[[:space:]]*[^#].*accept_ra' "${ROOT}/ops/sysctl/61-cs-hardening.conf"; then
    fail "sysctl sets accept_ra"
fi

apt=$(cat "${ROOT}/ops/apt/52unattended-upgrades-local")
assert_contains "unattended upgrades do not reboot" "${apt}" 'Unattended-Upgrade::Automatic-Reboot "false";'
assert_contains "unattended upgrades remove unused packages" "${apt}" 'Unattended-Upgrade::Remove-Unused-Dependencies "true";'

timer=$(cat "${ROOT}/ops/systemd/cs-reboot-if-idle.timer")
assert_contains "idle reboot window" "${timer}" "OnCalendar=*-*-* 04..07:05/20:00 America/Los_Angeles"
assert_contains "idle reboot is not persistent" "${timer}" "Persistent=false"
assert_contains "idle reboot delay" "${timer}" "RandomizedDelaySec=60"
service=$(cat "${ROOT}/ops/systemd/cs-reboot-if-idle.service")
assert_contains "idle reboot reads the port file" "${service}" "EnvironmentFile=-/etc/cs-server/reboot.env"
assert_contains "idle reboot runs the script" "${service}" "ExecStart=/usr/local/sbin/cs-reboot-if-idle"
assert_contains "offsite hook runs after the backup" "$(cat "${ROOT}/ops/systemd/offsite.conf")" \
    "ExecStartPost=%h/.local/bin/cs-server-offsite"
if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze calendar -- '*-*-* 04..07:05/20:00 America/Los_Angeles' >/dev/null
fi

# --- cs-players -------------------------------------------------------------

PLAYERS="${ROOT}/ops/cs-players"
python3 -m py_compile "${PLAYERS}"

source_info() {
    local players="$1" bots="$2" max="${3:-32}"
    {
        printf '\377\377\377\377I'
        printf '\030'
        printf '%s\000%s\000%s\000%s\000' "Test" "de_dust2" "cstrike" "Counter-Strike"
        printf '\012\000'
        printf '%b' "\\$(printf '%03o' "${players}")"
        printf '%b' "\\$(printf '%03o' "${max}")"
        printf '%b' "\\$(printf '%03o' "${bots}")"
        printf 'dln1.1.2.7\000'
    }
}

# GoldSrc 'm' reply: five strings, then players, max, protocol, type, os,
# password, mod=0, secure, bots.
goldsrc_info() {
    local players="$1" bots="$2"
    {
        printf '\377\377\377\377m'
        printf '%s\000%s\000%s\000%s\000%s\000' "192.0.2.10:27015" "Test" "de_dust2" "cstrike" "Counter-Strike"
        printf '%b' "\\$(printf '%03o' "${players}")" # players
        printf '\040' # max
        printf '\060' # protocol
        printf 'd'    # dedicated
        printf 'l'    # linux
        printf '\000' # no password
        printf '\000' # not a mod
        printf '\001' # secure
        printf '%b' "\\$(printf '%03o' "${bots}")"
    }
}

cat > "${WORK}/peer.py" <<'PY'
import socket
import sys

port_file, pkt, mode = sys.argv[1], sys.argv[2], sys.argv[3]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("127.0.0.1", 0))
with open(port_file, "w", encoding="ascii") as handle:
    handle.write(str(sock.getsockname()[1]))
payload = open(pkt, "rb").read()
data, addr = sock.recvfrom(4096)
if mode == "challenge":
    sock.sendto(b"\xff\xff\xff\xffA" + b"\x01\x02\x03\x04", addr)
    data, addr = sock.recvfrom(4096)
    if not data.endswith(b"\x01\x02\x03\x04"):
        sock.sendto(b"bad-challenge", addr)
        raise SystemExit(0)
sock.sendto(payload, addr)
PY

start_peer() {
    local pkt="$1" mode="$2" i=0
    rm -f "${WORK}/peer.port"
    python3 "${WORK}/peer.py" "${WORK}/peer.port" "${pkt}" "${mode}" &
    peer_pid=$!
    while [[ ! -s "${WORK}/peer.port" && "${i}" -lt 50 ]]; do
        sleep 0.05
        i=$((i + 1))
    done
    [[ -s "${WORK}/peer.port" ]] || fail "A2S peer did not bind"
}

stop_peer() {
    if [[ -n "${peer_pid}" ]]; then
        kill "${peer_pid}" 2>/dev/null || true
        wait "${peer_pid}" 2>/dev/null || true
        peer_pid=""
    fi
}

ask_players() {
    local port="$1"
    set +e
    output=$(python3 "${PLAYERS}" 127.0.0.1 "${port}" 2>"${WORK}/players.err")
    status=$?
    set -e
}

source_info 6 4 > "${WORK}/humans.pkt"
start_peer "${WORK}/humans.pkt" info
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
[[ "${status}" -eq 0 ]] || fail "source info: ${output} $(cat "${WORK}/players.err")"
assert_eq "source humans are players minus bots" "humans=2 players=6 bots=4 map=de_dust2" "${output}"

source_info 8 8 > "${WORK}/bots.pkt"
start_peer "${WORK}/bots.pkt" info
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "source bots only" "humans=0 players=8 bots=8 map=de_dust2" "${output}"

goldsrc_info 5 1 > "${WORK}/gold.pkt"
start_peer "${WORK}/gold.pkt" info
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
[[ "${status}" -eq 0 ]] || fail "goldsrc info: ${output} $(cat "${WORK}/players.err")"
assert_eq "goldsrc humans" "humans=4 players=5 bots=1 map=de_dust2" "${output}"

source_info 3 1 > "${WORK}/challenge.pkt"
start_peer "${WORK}/challenge.pkt" challenge
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
[[ "${status}" -eq 0 ]] || fail "challenge info: ${output} $(cat "${WORK}/players.err")"
assert_eq "challenge then info" "humans=2 players=3 bots=1 map=de_dust2" "${output}"

ask_players 1
[[ "${status}" -eq 2 ]] || fail "closed port should be unknown, got ${status}: ${output}"
assert_contains "closed port says unknown" "$(cat "${WORK}/players.err")" "unknown"

# --- Idle reboot ------------------------------------------------------------

REBOOT="${ROOT}/ops/cs-reboot-if-idle"
STUBS="${WORK}/stubs"
mkdir -p "${STUBS}" "${WORK}/listen" "${WORK}/answers"
cat > "${STUBS}/ss" <<'EOF'
#!/bin/bash
# The reboot script passes one filter argument: sport = :<port>
query="${!#}"
port="${query##*:}"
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
if [[ -f "${WHO_FILE}" ]]; then
    cat "${WHO_FILE}"
fi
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

reboot_case() {
    local extra="${1:-}"
    shift || true
    rm -f "${WORK}/reboot.out" "${WORK}/calls"
    : > "${WORK}/calls"
    set +e
    # shellcheck disable=SC2086 # optional extra env words are separate assignments
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${WORK}" \
        LISTEN_DIR="${WORK}/listen" ANSWER_DIR="${WORK}/answers" \
        WHO_FILE="${WORK}/who.txt" REBOOT_CALLS="${WORK}/calls" \
        CS_PLAYERS="${STUBS}/cs-players" \
        CS_REBOOT_REQUIRED_FILE="${WORK}/reboot-required" \
        CS_IDLE_SAMPLE_GAP=0 \
        ${extra} \
        bash "${REBOOT}" "$@" 2>&1)
    status=$?
    set -e
}

rm -rf "${WORK}/listen" "${WORK}/answers"
mkdir -p "${WORK}/listen" "${WORK}/answers"
reboot_case
assert_eq "no stamp" 0 "${status}"
assert_contains "no stamp says so" "${output}" "no reboot required"
assert_eq "no stamp does not reboot" "" "$(cat "${WORK}/calls")"

touch "${WORK}/reboot-required"
printf 'humans=0 players=0 bots=0\n' > "${WORK}/answers/27015"
touch "${WORK}/listen/27015"
reboot_case "" --dry-run
assert_contains "listening empty server would reboot" "${output}" "would reboot (dry run)"
assert_eq "dry run does not reboot" "" "$(cat "${WORK}/calls")"

printf 'humans=2 players=4 bots=2\n' > "${WORK}/answers/27015"
reboot_case "" --dry-run
assert_contains "humans block the reboot" "${output}" "port 27015: 2 human player(s); not rebooting"

touch "${WORK}/listen/27016"
printf 'unknown\n' > "${WORK}/answers/27016.unknown"
printf 'humans=0 players=8 bots=8\n' > "${WORK}/answers/27015"
reboot_case "" --dry-run
assert_contains "a silent listener blocks the reboot" "${output}" "port 27016: player count unknown"
assert_not_contains "a silent listener is not a reboot" "${output}" "would reboot"

rm -f "${WORK}/answers/27016.unknown" "${WORK}/listen/27016"
printf 'root     pts/0        2026-11-26 07:30\n' > "${WORK}/who.txt"
reboot_case "" --dry-run
assert_contains "an ssh session blocks the reboot" "${output}" "interactive session(s) logged in"
rm -f "${WORK}/who.txt" "${WORK}/reboot-required"

# No stamp, but the test flag says a reboot is pending. 27015 is empty.
reboot_case "CS_REBOOT_ASSUME_REQUIRED=1" --dry-run
assert_contains "assume-required still checks players" "${output}" "would reboot (dry run)"

touch "${WORK}/reboot-required"
reboot_case
assert_eq "idle reboot exits 0" 0 "${status}"
assert_contains "idle reboot asks systemd" "$(cat "${WORK}/calls")" "reboot"
assert_contains "idle reboot says it is rebooting" "${output}" "rebooting"

# A port that is not listening does not have to answer.
rm "${WORK}/listen/27015"
printf 'humans=9 players=9 bots=0\n' > "${WORK}/answers/27015"
reboot_case "CS_REBOOT_PORTS=27015" --dry-run
assert_contains "a closed port is ignored" "${output}" "would reboot (dry run)"

# --- Off-site backup --------------------------------------------------------

OFFSITE="${ROOT}/ops/cs-server-offsite"
mkdir -p "${WORK}/backups" "${WORK}/remote" "${WORK}/config"
printf 'x' > "${WORK}/backups/cs-server-state-new.tar.gz"
cat > "${STUBS}/rclone" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${RCLONE_CALLS}"
case "$1" in
    copy|delete) exit 0 ;;
    ls) printf '12 kept.tar.gz\n' ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${STUBS}/rclone"

offsite_case() {
    local env_file="${1:-}"
    shift || true
    : > "${WORK}/rclone.calls"
    set +e
    output=$(env -i PATH="${STUBS}:${PATH}" HOME="${WORK}/home-off" \
        CS_BACKUP_DIR="${WORK}/backups" CS_OFFSITE_ENV="${env_file}" \
        RCLONE_CALLS="${WORK}/rclone.calls" \
        "$@" \
        bash "${OFFSITE}" 2>&1)
    status=$?
    set -e
}
mkdir -p "${WORK}/home-off"

offsite_case "${WORK}/missing.env"
[[ "${status}" -ne 0 ]] || fail "missing credentials succeeded: ${output}"
assert_contains "missing credentials" "${output}" "not found"

printf 'OFFSITE_ENDPOINT=https://example.r2.cloudflarestorage.com\nOFFSITE_BUCKET=cs-server-backups\nOFFSITE_ACCESS_KEY_ID=test-key\nOFFSITE_SECRET_ACCESS_KEY=test-secret\n' \
    > "${WORK}/config/offsite.env"
chmod 644 "${WORK}/config/offsite.env"
offsite_case "${WORK}/config/offsite.env"
[[ "${status}" -ne 0 ]] || fail "mode 644 credentials succeeded: ${output}"
assert_contains "mode 644 is rejected" "${output}" "must be mode 600"

chmod 600 "${WORK}/config/offsite.env"
offsite_case "${WORK}/config/offsite.env"
[[ "${status}" -eq 0 ]] || fail "mode 600 credentials: ${output}"
calls=$(cat "${WORK}/rclone.calls")
assert_contains "upload keeps a one-day margin" "${calls}" "copy ${WORK}/backups offsite:cs-server-backups"
assert_contains "upload age is keep-days plus one" "${calls}" "--max-age 15d"
assert_contains "prune uses keep-days" "${calls}" "delete offsite:cs-server-backups"
assert_contains "prune min-age" "${calls}" "--min-age 14d"
assert_contains "lists the remote" "${calls}" "ls offsite:cs-server-backups"
assert_contains "rclone sees the endpoint" "${output}" "offsite: remote now holds:"
# The secret must not be echoed by the script itself.
assert_not_contains "secret stays out of the log" "${output}" "test-secret"

# OFFSITE_PRUNE=0: upload and list, never delete.
printf 'OFFSITE_PRUNE=0\n' >> "${WORK}/config/offsite.env"
offsite_case "${WORK}/config/offsite.env"
[[ "${status}" -eq 0 ]] || fail "prune off: ${output}"
calls=$(cat "${WORK}/rclone.calls")
assert_contains "prune off still uploads" "${calls}" "copy ${WORK}/backups offsite:cs-server-backups"
assert_not_contains "prune off never deletes" "${calls}" "delete"
assert_contains "prune off says so" "${output}" "not pruning (OFFSITE_PRUNE=0)"

sed 's/^OFFSITE_PRUNE=0$/OFFSITE_PRUNE=maybe/' "${WORK}/config/offsite.env" > "${WORK}/config/offsite.env.tmp"
mv "${WORK}/config/offsite.env.tmp" "${WORK}/config/offsite.env"
chmod 600 "${WORK}/config/offsite.env"
offsite_case "${WORK}/config/offsite.env"
[[ "${status}" -ne 0 ]] || fail "OFFSITE_PRUNE=maybe succeeded: ${output}"
assert_contains "a bad prune value is rejected" "${output}" "OFFSITE_PRUNE must be 0 or 1"
assert_eq "a bad prune value runs nothing" "" "$(cat "${WORK}/rclone.calls")"

offsite_case "" CS_OFFSITE_REMOTE="${WORK}/remote"
[[ "${status}" -eq 0 ]] || fail "local remote: ${output}"
assert_contains "local remote is the destination" "$(cat "${WORK}/rclone.calls")" "copy ${WORK}/backups ${WORK}/remote"

# --- fail2ban ---------------------------------------------------------------

bans=$(cat "${ROOT}/ops/fail2ban/50-bantime.conf")
assert_contains "ban length is 1h" "${bans}" "bantime = 1h"
assert_contains "ban window is 10m" "${bans}" "findtime = 10m"
assert_contains "bans grow" "${bans}" "bantime.increment = true"
assert_contains "bans stop at a week" "${bans}" "bantime.maxtime = 1w"
assert_not_contains "ban policy is not an sshd jail" "${bans}" "[sshd]"
assert_not_contains "ban policy does not set the ban action" "${bans}" "banaction"
assert_not_contains "ban policy does not set maxretry" "${bans}" "maxretry"

jail_tpl=$(cat "${ROOT}/ops/fail2ban/cs-server.local")
assert_contains "sshd jail template" "${jail_tpl}" "[sshd]"
assert_eq "one sshd section in the template" "1" \
    "$(count_lines "${ROOT}/ops/fail2ban/cs-server.local" "[sshd]")"
assert_contains "systemd backend" "${jail_tpl}" "backend = systemd"
assert_contains "journal match is ssh.service" "${jail_tpl}" \
    "journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd"
assert_not_contains "journal match is not the sshd unit name" "${jail_tpl}" "sshd.service"
assert_contains "maxretry 5" "${jail_tpl}" "maxretry = 5"
assert_contains "nftables ban action" "${jail_tpl}" "banaction = nftables"
assert_contains "nftables all-ports action" "${jail_tpl}" "banaction_allports = nftables[type=allports]"
assert_contains "port placeholder" "${jail_tpl}" "port = __SSH_PORT__"
if grep -Eq '^[[:space:]]*(bantime|findtime)' "${ROOT}/ops/fail2ban/cs-server.local"; then
    fail "sshd jail repeats the ban-length policy"
fi
sshd_defs=$(grep -l '\[sshd\]' "${ROOT}/ops/fail2ban/"* || true)
assert_eq "only the sshd jail file defines [sshd]" \
    "${ROOT}/ops/fail2ban/cs-server.local" "${sshd_defs}"

boot=$(cat "${ROOT}/ops/bootstrap-vps.sh")
assert_contains "bootstrap installs the ban policy" "${boot}" "fail2ban/50-bantime.conf"
assert_contains "bootstrap installs the sshd jail template" "${boot}" "fail2ban/cs-server.local"
assert_contains "bootstrap reloads fail2ban only after a change" "${boot}" \
    "systemctl reload fail2ban.service || systemctl restart fail2ban.service"
assert_not_contains "bootstrap does not define its own sshd jail" "${boot}" "[sshd]"

jail_dir="${WORK}/jail.d"
mkdir -p "${jail_dir}"
printf '[DEFAULT]\nbackend = systemd\n' > "${jail_dir}/defaults-debian.conf"
printf '[sshd]\nenabled = true\nbantime = 1h\n' > "${jail_dir}/cs-server.local"
printf '[DEFAULT]\nbantime = 10m\n' > "${jail_dir}/50-bantime.conf"
printf '[recidive]\nenabled = false\n' > "${jail_dir}/hand-added.local"
distro_jail=$(cat "${jail_dir}/defaults-debian.conf")
hand_jail=$(cat "${jail_dir}/hand-added.local")

write_jails() {
    local port="$1"
    set +e
    jail_output=$(CS_BOOTSTRAP_CALL=install_fail2ban_jails \
        CS_FAIL2BAN_DIR="${jail_dir}" \
        CS_SSH_PORT="${port}" \
        bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1)
    jail_status=$?
    set -e
}

write_jails 2222
[[ "${jail_status}" -eq 0 ]] || fail "write jails: ${jail_output}"
assert_eq "first write changes the files" "changed" "${jail_output}"
assert_eq "distro jail file is untouched" "${distro_jail}" "$(cat "${jail_dir}/defaults-debian.conf")"
assert_eq "an admin jail file is untouched" "${hand_jail}" "$(cat "${jail_dir}/hand-added.local")"
assert_eq "ban policy is the managed file" \
    "$(cat "${ROOT}/ops/fail2ban/50-bantime.conf")" "$(cat "${jail_dir}/50-bantime.conf")"
rendered=$(cat "${jail_dir}/cs-server.local")
assert_contains "port is the host ssh port" "${rendered}" "port = 2222"
assert_not_contains "placeholder is filled in" "${rendered}" "__SSH_PORT__"
assert_contains "installed jail uses nftables" "${rendered}" "banaction = nftables"
assert_contains "installed jail matches ssh.service" "${rendered}" \
    "journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd"
assert_contains "installed jail allows 5 tries" "${rendered}" "maxretry = 5"
if grep -Eq '^[[:space:]]*(bantime|findtime)' "${jail_dir}/cs-server.local"; then
    fail "installed sshd jail repeats the ban length"
fi
names=$(cd "${jail_dir}" && printf '%s\n' * | sort)
assert_eq "no extra jail file" \
    "$(printf '%s\n' 50-bantime.conf cs-server.local defaults-debian.conf hand-added.local | sort)" \
    "${names}"
sshd_n=0
for jail_file in "${jail_dir}/"*; do
    if grep -q '\[sshd\]' "${jail_file}"; then
        sshd_n=$((sshd_n + 1))
    fi
done
assert_eq "one sshd jail after install" "1" "${sshd_n}"

write_jails 2222
[[ "${jail_status}" -eq 0 ]] || fail "second write: ${jail_output}"
assert_eq "second write is a no-op" "unchanged" "${jail_output}"
assert_eq "second write keeps the ban policy" \
    "$(cat "${ROOT}/ops/fail2ban/50-bantime.conf")" "$(cat "${jail_dir}/50-bantime.conf")"
assert_eq "second write keeps the sshd jail" "${rendered}" "$(cat "${jail_dir}/cs-server.local")"

write_jails 22
[[ "${jail_status}" -eq 0 ]] || fail "port change: ${jail_output}"
assert_eq "a new ssh port rewrites the jail" "changed" "${jail_output}"
assert_contains "port follows the new ssh port" "$(cat "${jail_dir}/cs-server.local")" "port = 22"
assert_not_contains "old port is gone" "$(cat "${jail_dir}/cs-server.local")" "port = 2222"
assert_eq "a port change leaves the ban policy" \
    "$(cat "${ROOT}/ops/fail2ban/50-bantime.conf")" "$(cat "${jail_dir}/50-bantime.conf")"
assert_eq "a port change leaves the distro file" "${distro_jail}" "$(cat "${jail_dir}/defaults-debian.conf")"

jail_output=$(CS_BOOTSTRAP_CALL=install_fail2ban_jails \
    CS_FAIL2BAN_DIR=/etc/fail2ban/jail.d \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1) && jail_status=0 || jail_status=$?
[[ "${jail_status}" -ne 0 ]] || fail "hook accepted /etc: ${jail_output}"
assert_contains "hook refuses /etc" "${jail_output}" "must not be under /etc"

jail_output=$(CS_BOOTSTRAP_CALL=install_fail2ban_jails \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1) && jail_status=0 || jail_status=$?
[[ "${jail_status}" -ne 0 ]] || fail "hook ran without a directory: ${jail_output}"
assert_contains "hook requires the directory" "${jail_output}" "only for tests"

jail_output=$(CS_BOOTSTRAP_CALL=install_fail2ban_jails \
    CS_FAIL2BAN_DIR="jail.d" \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1) && jail_status=0 || jail_status=$?
[[ "${jail_status}" -ne 0 ]] || fail "hook accepted a relative directory: ${jail_output}"
assert_contains "hook requires an absolute directory" "${jail_output}" "absolute path"

jail_output=$(CS_BOOTSTRAP_CALL=nope \
    CS_FAIL2BAN_DIR="${jail_dir}" \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1) && jail_status=0 || jail_status=$?
[[ "${jail_status}" -ne 0 ]] || fail "hook accepted an unknown call: ${jail_output}"
assert_contains "hook rejects an unknown call" "${jail_output}" "only for tests"

# --- Hardening pass 2 -------------------------------------------------------

bash -n "${ROOT}/ops/bootstrap-vps.sh"
bash -n "${ROOT}/ops/needrestart-reboot-flag"
bash -n "${ROOT}/ops/ssh-revert.sh"
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning \
        "${ROOT}/ops/needrestart-reboot-flag" \
        "${ROOT}/ops/ssh-revert.sh" \
        "${ROOT}/ops/bootstrap-vps.sh"
fi

extra=$(cat "${ROOT}/ops/sysctl/62-cs-hardening-extra.conf")
assert_contains "pass 2 ignores broadcast icmp" "${extra}" "net.ipv4.icmp_echo_ignore_broadcasts = 1"
assert_contains "pass 2 sets protected fifos" "${extra}" "fs.protected_fifos = 2"
assert_contains "pass 2 restricts kernel pointers" "${extra}" "kernel.kptr_restrict = 2"
assert_contains "pass 2 restricts dmesg" "${extra}" "kernel.dmesg_restrict = 1"
assert_contains "pass 2 disables unprivileged bpf" "${extra}" "kernel.unprivileged_bpf_disabled = 2"
assert_contains "pass 2 sets default rp_filter" "${extra}" "net.ipv4.conf.default.rp_filter = 1"
assert_contains "sysrq stays commented" "${extra}" "#kernel.sysrq = 0"
assert_contains "martian logging stays commented" "${extra}" "#net.ipv4.conf.all.log_martians = 1"
assert_contains "default martian logging stays commented" "${extra}" "#net.ipv4.conf.default.log_martians = 1"
if grep -Eq '^[[:space:]]*[^#].*(sysrq|log_martians|accept_ra|user.max_user_namespaces)' \
    "${ROOT}/ops/sysctl/62-cs-hardening-extra.conf"; then
    fail "pass 2 sysctl enables sysrq, martians, accept_ra, or user namespaces"
fi
assert_contains "swappiness file records the live filename" \
    "$(cat "${ROOT}/ops/sysctl/60-cs-server.conf")" "60-game-host.conf"
assert_contains "61 points at the commented settings" \
    "$(cat "${ROOT}/ops/sysctl/61-cs-hardening.conf")" "62-cs-hardening-extra.conf"

mods=$(cat "${ROOT}/ops/modprobe/cs-server.conf")
for banned in dccp sctp rds tipc usb-storage firewire-core cramfs udf; do
    assert_contains "blacklist ${banned}" "${mods}" "install ${banned} /bin/false"
done
for needed in overlay tun veth bridge nft_tables br_netfilter; do
    assert_not_contains "blacklist leaves ${needed} loadable" "${mods}" "install ${needed} "
done

nr=$(cat "${ROOT}/ops/needrestart/50-list-only.conf")
assert_contains "needrestart only lists" "${nr}" "\$nrconf{restart} = 'l';"
assert_contains "needrestart skips kernel hints" "${nr}" "\$nrconf{kernelhints} = 0;"
hook=$(cat "${ROOT}/ops/apt/99zz-reboot-flag")
assert_contains "apt hook runs the flag script" "${hook}" "/usr/local/sbin/needrestart-reboot-flag"
assert_contains "apt hook cannot fail the install" "${hook}" "|| true"

pass2=$(cat "${ROOT}/ops/ssh/01-cs-hardening.conf.in")
assert_contains "pass 2 raises the log level" "${pass2}" "LogLevel VERBOSE"
assert_contains "pass 2 turns tcp keepalive off" "${pass2}" "TCPKeepAlive no"
assert_contains "pass 2 blocks user environment" "${pass2}" "PermitUserEnvironment no"
assert_contains "pass 2 has an AllowUsers placeholder" "${pass2}" "AllowUsers __ALLOW_USERS__"
assert_contains "pass 2 keeps sha2 etm macs" "${pass2}" "hmac-sha2-512-etm@openssh.com"
if grep -Eq '^(Port|PasswordAuthentication|PermitRootLogin|KbdInteractiveAuthentication|PubkeyAuthentication)[[:space:]]' \
    "${ROOT}/ops/ssh/01-cs-hardening.conf.in"; then
    fail "pass 2 sshd drop-in changes login methods or the port"
fi
if grep -q 'hmac-sha1' "${ROOT}/ops/ssh/01-cs-hardening.conf.in"; then
    fail "pass 2 sshd drop-in keeps a sha1 mac"
fi

assert_contains "bootstrap installs the pass 2 sysctl" "${boot}" "sysctl/62-cs-hardening-extra.conf"
assert_contains "bootstrap installs the module blacklist" "${boot}" "modprobe/cs-server.conf"
assert_contains "bootstrap installs the needrestart conf" "${boot}" "needrestart/50-list-only.conf"
assert_contains "bootstrap installs the reboot-flag script" "${boot}" "needrestart-reboot-flag"
assert_contains "bootstrap installs the apt hook" "${boot}" "apt/99zz-reboot-flag"
assert_contains "bootstrap renders the pass 2 drop-in" "${boot}" "ssh/01-cs-hardening.conf.in"
assert_contains "bootstrap arms the revert timer" "${boot}" "cs-ssh-revert"
assert_contains "needrestart files are installed before packages" "${boot}" "install_needrestart_files"

rendered=$(CS_BOOTSTRAP_CALL=render_ssh_pass2 CS_ALLOW_USERS="root cs" \
    bash "${ROOT}/ops/bootstrap-vps.sh")
assert_contains "rendered AllowUsers" "${rendered}" "AllowUsers root cs"
assert_not_contains "placeholder is filled" "${rendered}" "__ALLOW_USERS__"
plain=$(CS_BOOTSTRAP_CALL=render_ssh_pass2 bash "${ROOT}/ops/bootstrap-vps.sh")
if grep -q '^AllowUsers ' <<< "${plain}"; then
    fail "omitted AllowUsers drops the line: ${plain}"
fi
assert_contains "omitted AllowUsers keeps the log level" "${plain}" "LogLevel VERBOSE"

hook_boot() {
    set +e
    hook_out=$(env -i PATH="${PATH}" "$@" bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1)
    hook_status=$?
    set -e
}

hook_boot SUDO_USER=cs CS_ALLOW_USERS="root" CS_BOOTSTRAP_CALL=check_allow_users
[[ "${hook_status}" -ne 0 ]] || fail "list without the invoking user succeeded: ${hook_out}"
assert_contains "invoking user is required" "${hook_out}" "AllowUsers must include the user running this (cs)"

hook_boot SUDO_USER=root CS_ALLOW_USERS="root nosuchuserzz" CS_BOOTSTRAP_CALL=check_allow_users
[[ "${hook_status}" -ne 0 ]] || fail "missing user succeeded: ${hook_out}"
assert_contains "missing user is refused" "${hook_out}" "AllowUsers: no such user nosuchuserzz"

mkdir -p "${WORK}/id-ok"
cat > "${WORK}/id-ok/id" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${WORK}/id-ok/id"
hook_boot PATH="${WORK}/id-ok:/usr/bin:/bin" SUDO_USER=cs \
    CS_ALLOW_USERS="root cs" CS_DEPLOY_USER=cs CS_DEPLOY_HOME="${WORK}/empty-home" \
    CS_ROOT_AUTHORIZED_KEYS="${WORK}/missing-root-keys" CS_BOOTSTRAP_CALL=check_allow_users
[[ "${hook_status}" -ne 0 ]] || fail "list with no keys succeeded: ${hook_out}"
assert_contains "a list with no keys is refused" "${hook_out}" "No listed user has an authorized_keys file"

mkdir -p "${WORK}/empty-home/.ssh" "${WORK}/root-key-dir"
printf 'ssh-ed25519 AAAA test\n' > "${WORK}/empty-home/.ssh/authorized_keys"
printf 'ssh-ed25519 AAAA test\n' > "${WORK}/root-key-dir/authorized_keys"
hook_boot PATH="${WORK}/id-ok:/usr/bin:/bin" SUDO_USER=cs \
    CS_ALLOW_USERS="root cs" CS_DEPLOY_USER=cs CS_DEPLOY_HOME="${WORK}/empty-home" \
    CS_ROOT_AUTHORIZED_KEYS="${WORK}/root-key-dir/authorized_keys" \
    CS_BOOTSTRAP_CALL=check_allow_users
[[ "${hook_status}" -eq 0 ]] || fail "valid AllowUsers list: ${hook_out}"
assert_eq "valid AllowUsers list is echoed" "ok root cs" "${hook_out}"

ssh-keygen -q -t ed25519 -f "${WORK}/pass2-key" -N ""
mkdir -p "${WORK}/resolve-home/.ssh" "${WORK}/resolve-root"
cp "${WORK}/pass2-key.pub" "${WORK}/resolve-home/.ssh/authorized_keys"
cp "${WORK}/pass2-key.pub" "${WORK}/resolve-root/authorized_keys"
resolved=$(CS_DEPLOY_USER=cstest CS_DEPLOY_HOME="${WORK}/resolve-home" \
    CS_ROOT_AUTHORIZED_KEYS="${WORK}/resolve-root/authorized_keys" \
    CS_BOOTSTRAP_CALL=resolve_allow_users bash "${ROOT}/ops/bootstrap-vps.sh")
assert_eq "both keys default AllowUsers" "root cstest" "${resolved}"
rm -f "${WORK}/resolve-root/authorized_keys"
resolved=$(CS_DEPLOY_USER=cstest CS_DEPLOY_HOME="${WORK}/resolve-home" \
    CS_ROOT_AUTHORIZED_KEYS="${WORK}/resolve-root/authorized_keys" \
    CS_BOOTSTRAP_CALL=resolve_allow_users bash "${ROOT}/ops/bootstrap-vps.sh")
assert_eq "one key leaves AllowUsers unset" "" "${resolved}"

FLAG_SH="${ROOT}/ops/needrestart-reboot-flag"
mkdir -p "${WORK}/nr"
cat > "${WORK}/nr/needrestart" <<'EOF'
#!/bin/bash
cat "${NEEDRESTART_OUT}"
EOF
cat > "${WORK}/nr/logger" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${WORK}/nr/needrestart" "${WORK}/nr/logger"
nr_case() {
    local mode="${1:-}"
    rm -f "${WORK}/nr/flag" "${WORK}/nr/flag.pkgs"
    set +e
    if [[ -n "${mode}" ]]; then
        nr_out=$(env -i PATH="${WORK}/nr:/usr/bin:/bin" NEEDRESTART_OUT="${WORK}/nr/out" \
            REBOOT_REQUIRED_FILE="${WORK}/nr/flag" \
            bash "${FLAG_SH}" "${mode}" 2>&1)
    else
        nr_out=$(env -i PATH="${WORK}/nr:/usr/bin:/bin" NEEDRESTART_OUT="${WORK}/nr/out" \
            REBOOT_REQUIRED_FILE="${WORK}/nr/flag" \
            bash "${FLAG_SH}" 2>&1)
    fi
    nr_status=$?
    set -e
}
printf 'NEEDRESTART-KSTA: 1\nNEEDRESTART-SVC: ssh.service\n' > "${WORK}/nr/out"
nr_case --dry-run
[[ "${nr_status}" -eq 0 ]] || fail "ordinary service flagged: ${nr_out}"
assert_eq "ssh.service does not need a reboot" "no reboot needed" "${nr_out}"
[[ ! -e "${WORK}/nr/flag" ]] || fail "dry run wrote the reboot flag"

printf 'NEEDRESTART-KSTA: 2\n' > "${WORK}/nr/out"
nr_case --dry-run
assert_eq "pending kernel would flag" "would flag reboot: kernel" "${nr_out}"

printf 'NEEDRESTART-KSTA: 3\nNEEDRESTART-SVC: systemd-user\nNEEDRESTART-SVC: user@1000.service\n' \
    > "${WORK}/nr/out"
nr_case --dry-run
assert_eq "kernel and user manager would flag" \
    "would flag reboot: kernel, systemd-user user@1000.service" "${nr_out}"

printf 'NEEDRESTART-KSTA: 1\nNEEDRESTART-SVC: dbus.service\n' > "${WORK}/nr/out"
nr_case --dry-run
assert_eq "dbus would flag" "would flag reboot: dbus.service" "${nr_out}"

printf 'NEEDRESTART-KSTA: 1\nNEEDRESTART-SVC: dbus-broker.service\n' > "${WORK}/nr/out"
nr_case --dry-run
assert_eq "dbus-broker would flag" "would flag reboot: dbus-broker.service" "${nr_out}"

printf 'NEEDRESTART-KSTA: 2\n' > "${WORK}/nr/out"
nr_case
[[ "${nr_status}" -eq 0 ]] || fail "flag write: ${nr_out}"
assert_contains "flag file asks for a restart" "$(cat "${WORK}/nr/flag")" "System restart required"
assert_eq "pkgs names the kernel" "needrestart: kernel" "$(cat "${WORK}/nr/flag.pkgs")"
env -i PATH="${WORK}/nr:/usr/bin:/bin" NEEDRESTART_OUT="${WORK}/nr/out" \
    REBOOT_REQUIRED_FILE="${WORK}/nr/flag" bash "${FLAG_SH}" >/dev/null
assert_eq "second run keeps a single flag header" "1" \
    "$(grep -c 'System restart required' "${WORK}/nr/flag")"
assert_eq "second run records the reason again" "2" \
    "$(grep -c 'needrestart: kernel' "${WORK}/nr/flag.pkgs")"
nr_out=$(env -i PATH="/bin" REBOOT_REQUIRED_FILE="${WORK}/nr/absent" \
    bash "${FLAG_SH}" --dry-run)
assert_eq "missing needrestart is a no-op" "" "${nr_out}"

audit_root="${WORK}/audit-root"
mkdir -p \
    "${audit_root}/etc/sudoers.d" "${audit_root}/etc/ssh/sshd_config.d" \
    "${audit_root}/etc/sysctl.d" "${audit_root}/root/.ssh" "${audit_root}/home/cs/.ssh" \
    "${audit_root}/home/other"
touch "${audit_root}/etc/sudoers" "${audit_root}/etc/crontab"
rules=$(CS_BOOTSTRAP_CALL=render_audit_rules CS_AUDIT_ROOT="${audit_root}" \
    bash "${ROOT}/ops/bootstrap-vps.sh")
assert_contains "audit watches passwd" "${rules}" "-w /etc/passwd -p wa -k identity"
assert_contains "audit watches sudoers" "${rules}" "-w /etc/sudoers -p wa -k sudoers"
assert_contains "audit watches sshd_config" "${rules}" "-w /etc/ssh/sshd_config -p wa -k sshd"
assert_contains "audit watches sshd drop-ins" "${rules}" "-w /etc/ssh/sshd_config.d -p wa -k sshd"
assert_contains "audit watches root keys" "${rules}" "-w /root/.ssh -p wa -k ssh_keys"
assert_contains "audit watches the deploy user keys" "${rules}" "-w /home/cs/.ssh -p wa -k ssh_keys"
assert_not_contains "audit skips a home with no keys" "${rules}" "/home/other"
assert_contains "audit watches crontab" "${rules}" "-w /etc/crontab -p wa -k config"
assert_contains "audit watches sysctl" "${rules}" "-w /etc/sysctl.d -p wa -k config"
assert_not_contains "audit skips nftables when it is absent" "${rules}" "nftables"
assert_contains "audit watches module loads" "${rules}" \
    "-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules"

perms="${WORK}/perms-root"
mkdir -p \
    "${perms}/etc/ssh" "${perms}/etc/sudoers.d" "${perms}/root/.ssh" \
    "${perms}/home/cs/.config/cs-server"
printf 'x\n' > "${perms}/etc/crontab"
printf 'x\n' > "${perms}/etc/ssh/sshd_config"
printf 'x\n' > "${perms}/root/.ssh/authorized_keys"
printf 'SECRET\n' > "${perms}/home/cs/.config/cs-server/offsite.env"
printf 'keep\n' > "${perms}/home/cs/.config/cs-server/notes.txt"
printf 'x\n' > "${perms}/home/cs/.config/cs-server/extra.env"
chmod 644 "${perms}/etc/crontab" "${perms}/etc/ssh/sshd_config" \
    "${perms}/root/.ssh/authorized_keys" \
    "${perms}/home/cs/.config/cs-server/offsite.env" \
    "${perms}/home/cs/.config/cs-server/notes.txt" \
    "${perms}/home/cs/.config/cs-server/extra.env"
chmod 755 "${perms}/etc/sudoers.d" "${perms}/root" "${perms}/root/.ssh" \
    "${perms}/home/cs/.config/cs-server"
CS_BOOTSTRAP_CALL=install_perms CS_PERMS_ROOT="${perms}" \
    CS_DEPLOY_USER=cs CS_DEPLOY_HOME="${perms}/home/cs" \
    CS_HARDEN_PRIVATE_FILES="${perms}/home/cs/.config/cs-server/extra.env" \
    bash "${ROOT}/ops/bootstrap-vps.sh" >/dev/null
assert_eq "crontab is 600" "600" "$(mode_of "${perms}/etc/crontab")"
assert_eq "sshd_config is 600" "600" "$(mode_of "${perms}/etc/ssh/sshd_config")"
assert_eq "sudoers.d is 750" "750" "$(mode_of "${perms}/etc/sudoers.d")"
assert_eq "root home is 700" "700" "$(mode_of "${perms}/root")"
assert_eq "root ssh dir is 700" "700" "$(mode_of "${perms}/root/.ssh")"
assert_eq "root authorized_keys is 600" "600" "$(mode_of "${perms}/root/.ssh/authorized_keys")"
assert_eq "cs-server config dir is 700" "700" "$(mode_of "${perms}/home/cs/.config/cs-server")"
assert_eq "offsite env is 600" "600" "$(mode_of "${perms}/home/cs/.config/cs-server/offsite.env")"
assert_eq "extra private file is 600" "600" "$(mode_of "${perms}/home/cs/.config/cs-server/extra.env")"
assert_eq "a non-env file keeps its mode" "644" "$(mode_of "${perms}/home/cs/.config/cs-server/notes.txt")"
assert_contains "perms log records the old mode" "$(cat "${perms}/perms-before.txt")" "644 ${perms}/etc/crontab"
before_lines=$(wc -l < "${perms}/perms-before.txt")
CS_BOOTSTRAP_CALL=install_perms CS_PERMS_ROOT="${perms}" \
    CS_DEPLOY_USER=cs CS_DEPLOY_HOME="${perms}/home/cs" \
    bash "${ROOT}/ops/bootstrap-vps.sh" >/dev/null
assert_eq "second perms run changes nothing" "${before_lines}" "$(wc -l < "${perms}/perms-before.txt")"
hook_boot CS_BOOTSTRAP_CALL=install_perms CS_PERMS_ROOT=/etc CS_DEPLOY_HOME=/etc/cs
[[ "${hook_status}" -ne 0 ]] || fail "perms hook accepted /etc: ${hook_out}"
assert_contains "perms hook refuses a host path" "${hook_out}" "must not be a host path"

retire="${WORK}/retire"
mkdir -p "${retire}"
printf 'same\n' > "${retire}/src" 
printf 'same\n' > "${retire}/old"
CS_BOOTSTRAP_CALL=retire_same_file CS_RETIRE_ROOT="${retire}" \
    CS_RETIRE_OLD="${retire}/old" CS_RETIRE_SRC="${retire}/src" \
    bash "${ROOT}/ops/bootstrap-vps.sh" >/dev/null
[[ ! -e "${retire}/old" ]] || fail "identical duplicate was kept"
printf 'other\n' > "${retire}/old"
retire_out=$(CS_BOOTSTRAP_CALL=retire_same_file CS_RETIRE_ROOT="${retire}" \
    CS_RETIRE_OLD="${retire}/old" CS_RETIRE_SRC="${retire}/src" \
    bash "${ROOT}/ops/bootstrap-vps.sh" 2>&1)
assert_contains "a different file is kept" "${retire_out}" "Left ${retire}/old in place"
[[ -f "${retire}/old" ]] || fail "a different file was removed"

REVERT="${ROOT}/ops/ssh-revert.sh"
set +e
revert_out=$(bash "${REVERT}" /tmp/not-a-cs-server-backup 2>&1)
revert_status=$?
set -e
[[ "${revert_status}" -ne 0 ]] || fail "revert accepted a backup outside /root: ${revert_out}"
assert_contains "revert refuses a foreign backup" "${revert_out}" "refusing backup"
set +e
revert_out=$(bash "${REVERT}" "${WORK}/backup" /tmp/not-ssh 2>&1)
revert_status=$?
set -e
[[ "${revert_status}" -ne 0 ]] || fail "revert accepted a strange ssh dir: ${revert_out}"
assert_contains "revert refuses a strange ssh dir" "${revert_out}" "refusing ssh dir"

revert_etc="${WORK}/revert/etc/ssh"
revert_bak="${WORK}/revert/backup"
mkdir -p "${revert_etc}/sshd_config.d" "${revert_bak}/sshd_config.d" "${WORK}/revert/bin"
printf 'NEW\n' > "${revert_etc}/sshd_config"
printf 'NEW\n' > "${revert_etc}/sshd_config.d/01-cs-hardening.conf"
printf 'OLD\n' > "${revert_bak}/sshd_config"
printf 'OLD\n' > "${revert_bak}/sshd_config.d/00-cs-server.conf"
cat > "${WORK}/revert/bin/sshd" <<'EOF'
#!/bin/bash
if [[ -n "${SSHD_FAIL:-}" ]]; then
    exit 1
fi
exit 0
EOF
cat > "${WORK}/revert/bin/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${SYSTEMCTL_CALLS}"
if [[ "$1" == "cat" && "$2" == "ssh.service" ]]; then
    exit 0
fi
exit 0
EOF
cat > "${WORK}/revert/bin/logger" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${WORK}/revert/bin/"*
: > "${WORK}/revert/calls"
env -i PATH="${WORK}/revert/bin:/usr/bin:/bin" SYSTEMCTL_CALLS="${WORK}/revert/calls" \
    bash "${REVERT}" "${revert_bak}" "${revert_etc}"
assert_eq "revert restores sshd_config" "OLD" "$(cat "${revert_etc}/sshd_config")"
assert_eq "revert restores the old drop-in" "OLD" "$(cat "${revert_etc}/sshd_config.d/00-cs-server.conf")"
[[ ! -e "${revert_etc}/sshd_config.d/01-cs-hardening.conf" ]] || fail "revert kept the new drop-in"
assert_contains "revert reloads ssh" "$(cat "${WORK}/revert/calls")" "reload ssh"
printf 'NEW\n' > "${revert_etc}/sshd_config"
: > "${WORK}/revert/calls"
set +e
revert_out=$(env -i PATH="${WORK}/revert/bin:/usr/bin:/bin" SYSTEMCTL_CALLS="${WORK}/revert/calls" \
    SSHD_FAIL=1 bash "${REVERT}" "${revert_bak}" "${revert_etc}" 2>&1)
revert_status=$?
set -e
[[ "${revert_status}" -ne 0 ]] || fail "revert reloaded after sshd -t failed: ${revert_out}"
assert_contains "revert names the failed check" "${revert_out}" "sshd -t failed"
assert_not_contains "a failed check does not reload" "$(cat "${WORK}/revert/calls")" "reload"

os_plan="${WORK}/os-release"
printf 'ID=debian\nVERSION_ID="13"\n' > "${os_plan}"
plan=$(env -i PATH="/usr/bin:/bin" CS_OS_RELEASE="${os_plan}" CS_SSH_PORT=22 \
    bash "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "dry-run names pass 2" "${plan}" "62-cs-hardening-extra.conf"
assert_contains "dry-run leaves authentication alone" "${plan}" "authentication unchanged"

# --- sshd first match -------------------------------------------------------

if ! command -v sshd >/dev/null 2>&1 || ! sudo -n true >/dev/null 2>&1; then
    printf 'sshd first-match check skipped (sshd or sudo unavailable)\n'
else
    sudo -n mkdir -p /run/sshd
    sudo -n chmod 755 /run/sshd
    sshd_work="${WORK}/sshd"
    mkdir -p "${sshd_work}/sshd_config.d"
    ssh-keygen -q -t ed25519 -f "${sshd_work}/host_ed25519" -N ""
    cat > "${sshd_work}/sshd_config" <<EOF
Include ${sshd_work}/sshd_config.d/*.conf
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
X11Forwarding yes
AllowAgentForwarding yes
MaxAuthTries 6
LoginGraceTime 120
PermitEmptyPasswords yes
PubkeyAuthentication no
Port 22
HostKey ${sshd_work}/host_ed25519
PidFile ${sshd_work}/sshd.pid
UsePAM no
EOF
    cat > "${sshd_work}/sshd_config.d/99-ctrl.conf" <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
EOF
    cp "${ROOT}/ops/ssh/00-cs-server.conf" "${sshd_work}/sshd_config.d/00-cs-server.conf"
    CS_BOOTSTRAP_CALL=render_ssh_pass2 CS_ALLOW_USERS="root" \
        bash "${ROOT}/ops/bootstrap-vps.sh" > "${sshd_work}/sshd_config.d/01-cs-hardening.conf"
    effective=$(sudo -n sshd -T -f "${sshd_work}/sshd_config")
    assert_contains "effective root login is key only" "${effective}" "permitrootlogin without-password"
    assert_contains "effective passwords are off" "${effective}" "passwordauthentication no"
    assert_contains "effective keyboard-interactive is off" "${effective}" "kbdinteractiveauthentication no"
    assert_contains "effective x11 is off" "${effective}" "x11forwarding no"
    assert_contains "effective agent forwarding is off" "${effective}" "allowagentforwarding no"
    assert_contains "effective auth tries" "${effective}" "maxauthtries 3"
    assert_contains "effective grace time" "${effective}" "logingracetime 30"
    assert_contains "effective empty passwords" "${effective}" "permitemptypasswords no"
    assert_contains "effective pubkey" "${effective}" "pubkeyauthentication yes"
    assert_contains "effective log level" "${effective}" "loglevel VERBOSE"
    assert_contains "effective tcp keepalive" "${effective}" "tcpkeepalive no"
    assert_contains "effective user environment" "${effective}" "permituserenvironment no"
    assert_contains "effective macs keep sha2-etm" "${effective}" "hmac-sha2-512-etm@openssh.com"
    assert_not_contains "effective macs drop sha1" "${effective}" "hmac-sha1"
    assert_contains "effective allowusers" "${effective}" "allowusers root"
    assert_contains "effective port stays 22" "${effective}" "port 22"
fi

printf 'vps hardening tests passed\n'
