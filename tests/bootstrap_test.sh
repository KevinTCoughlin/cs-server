#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# ops/bootstrap-vps.sh --dry-run: the plan for Debian 13, Debian 12 and
# Ubuntu 24.04, with the host's package manager and sshd hidden. A dry run
# that exits 0 has not called apt-get or useradd (they are not on PATH).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
STUBS="${WORK}/stubs"
mkdir -p "${STUBS}"

os_file() {
    local id="$1" version="$2" path="${WORK}/${1}-${2}"
    printf 'ID=%s\nVERSION_ID="%s"\n' "${id}" "${version}" > "${path}"
    printf '%s\n' "${path}"
}

expect_ok() {
    if [[ "${status}" -ne 0 ]]; then
        fail "$1: expected success, got ${status}: ${output}"
    fi
}

expect_die() {
    if [[ "${status}" -eq 0 ]]; then
        fail "$1: expected a failure, but it succeeded: ${output}"
    fi
    assert_contains "$1" "${output}" "$2"
}

BASH_BIN=$(command -v bash)
DEBIAN13=$(os_file debian 13)
DEBIAN12=$(os_file debian 12)
UBUNTU=$(os_file ubuntu 24.04)
UNKNOWN=$(os_file arch 1)
KEY_DIR="${WORK}/keys"
mkdir -p "${KEY_DIR}"
ssh-keygen -t ed25519 -f "${KEY_DIR}/id_ed25519" -N "" -q
KEY=$(cat "${KEY_DIR}/id_ed25519.pub")
SSH_KEYGEN=$(command -v ssh-keygen)
MKTEMP=$(command -v mktemp)

# PATH hides the host's sshd, ufw, podman and apt so the plan is the distro's.
run_boot() {
    local os="$1"
    shift
    set +e
    output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${os}" CS_SSH_PORT=22 \
        "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" "$@" 2>&1)
    status=$?
    set -e
}

run_boot "${DEBIAN13}" --help
expect_ok "--help"
assert_contains "--help mentions dry-run" "${output}" "--dry-run"
assert_contains "--help mentions the key flag" "${output}" "--ssh-key"
assert_contains "--help mentions opting out of the daily restart" "${output}" "--no-restart"
assert_contains "--help mentions installing only the daily restart" "${output}" "--restart-only"
assert_contains "--help mentions ssh hardening" "${output}" "--harden-ssh"
assert_contains "--help mentions allow-users" "${output}" "--allow-users"
assert_contains "--help mentions confirm-ssh" "${output}" "--confirm-ssh"
assert_contains "--help mentions host key regeneration" "${output}" "--regenerate-host-keys"
assert_contains "--help mentions nopasswd sudo" "${output}" "--nopasswd-sudo"

run_boot "${DEBIAN13}" --not-a-flag
expect_die "unknown option" "Unknown option"

run_boot "${DEBIAN13}" --user root --dry-run
expect_die "root is not a deploy user" "not root"

run_boot "${DEBIAN13}" --user BadName --dry-run
expect_die "uppercase user" "Invalid deploy user"

run_boot "${DEBIAN13}" --ssh-key $'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOnlyForTheDryRun\nPermitRootLogin yes' --dry-run
expect_die "key with a newline" "single line"

run_boot "${UNKNOWN}" --user cstest193c --dry-run
expect_die "unsupported distro" "Debian 13"

run_boot "${DEBIAN13}" --user cstest193c --dry-run
expect_ok "debian 13 dry-run"
assert_contains "debian 13 user" "${output}" "Deploy user: cstest193c (will create)"
assert_contains "debian 13 engine" "${output}" "Engine: podman (Debian 13 ships Podman 5)"
assert_contains "debian 13 packages" "${output}" "podman uidmap"
assert_contains "debian 13 installs python3 for player queries" "${output}" "python3"
assert_contains "debian 13 installs rclone for off-site backups" "${output}" "rclone"
assert_contains "debian 13 installs curl before downloads" "${output}" "install ca-certificates and curl before anything is fetched"
assert_not_contains "debian 13 is not Docker" "${output}" "docker.io"
assert_contains "debian 13 leaves sshd" "${output}" "authentication unchanged"
assert_contains "debian 13 does not reboot from unattended-upgrades" "${output}" "no automatic reboot"
assert_contains "debian 13 grows ssh bans" "${output}" "fail2ban sshd jail (1h bans, growing to 1w, nftables)"
assert_contains "debian 13 installs the idle reboot timer" "${output}" "cs-reboot-if-idle.timer"
assert_contains "debian 13 installs the admin helper" "${output}" "Admin helper: /usr/local/bin/cs"
assert_contains "debian 13 schedules the restore test" "${output}" "Restore test: monthly"
assert_contains "debian 13 rolls main" "${output}" "tracks main"
assert_contains "debian 13 leaves host keys" "${output}" "SSH host keys: left as they are"
assert_contains "debian 13 off-site hook stays off without credentials" "${output}" "offsite.env is mode 600"
assert_contains "debian 13 firewall" "${output}" "Firewall: nftables, SSH 22/tcp, game 27015/udp, 27016/udp, query-flood unit"
assert_contains "debian 13 reloads both nftables units" "${output}" "Firewall reload: systemctl reload cs-server-input cs-server-firewall"
assert_contains "debian 13 linger" "${output}" "Linger: loginctl enable-linger cstest193c"
assert_contains "debian 13 pulls network-online into boot" "${output}" "Boot: systemctl add-wants multi-user.target network-online.target"
assert_contains "debian 13 clears an inherited DoD mode" "${output}" "-u CS_DOD_MODE"
assert_not_contains "debian 13 does not pass a DoD mode" "${output}" "CS_DOD_MODE="
assert_contains "debian 13 backups" "${output}" "Backups: on, daily, keep 14"
assert_contains "debian 13 daily restart" "${output}" "Daily restart: on, 05:00 America/Los_Angeles, every 20 min until 08:00, only with no human players"
assert_contains "debian 13 install command" "${output}" "runuser -u cstest193c"
assert_contains "debian 13 pins the runtime" "${output}" "CS_RUNTIME=podman"
assert_contains "debian 13 turns backups on" "${output}" "CS_BACKUP=1"
assert_not_contains "debian 13 does not install Day of Defeat" "${output}" "CS_GAME=dod"
assert_contains "debian 13 uses the checkout installer" "${output}" "${ROOT}/install.sh"
assert_contains "debian 13 changed nothing" "${output}" "Dry run: nothing was changed"
assert_contains "debian 13 installs pass 2 sysctl" "${output}" "62-cs-hardening-extra.conf"
assert_contains "debian 13 leaves sysrq commented" "${output}" "sysrq and log_martians stay commented"
assert_contains "debian 13 installs auditd" "${output}" "auditd"
assert_contains "debian 13 installs needrestart" "${output}" "needrestart"
assert_contains "debian 13 installs debsums" "${output}" "debsums"
assert_contains "debian 13 installs apt-show-versions" "${output}" "apt-show-versions"
if id cstest193c >/dev/null 2>&1; then
    fail "dry-run created the deploy user"
fi

run_boot "${DEBIAN12}" --user cstest193c --dry-run
expect_ok "debian 12 dry-run"
assert_contains "debian 12 engine" "${output}" "Engine: docker (Debian 12's Podman is 4.3, older than Quadlet (4.4))"
assert_contains "debian 12 packages" "${output}" "docker.io"
assert_not_contains "debian 12 does not install podman" "${output}" "podman uidmap"
assert_not_contains "debian 12 docker does not wait on network-online" "${output}" "add-wants multi-user.target network-online.target"

run_boot "${UBUNTU}" --user cstest193c --dry-run
expect_ok "ubuntu 24.04 dry-run"
assert_contains "ubuntu engine" "${output}" "Engine: podman (Ubuntu 24.04 ships Podman 4.9; health-gated auto-update rollback needs Podman 5)"
assert_contains "ubuntu packages" "${output}" "podman uidmap"
assert_contains "ubuntu pulls network-online into boot" "${output}" "Boot: systemctl add-wants multi-user.target network-online.target"

# ssh-keygen and mktemp, and nothing else the host firewall would add.
SSH_TOOLS="${WORK}/ssh-tools"
mkdir -p "${SSH_TOOLS}"
ln -s "${SSH_KEYGEN}" "${SSH_TOOLS}/ssh-keygen"
ln -s "${MKTEMP}" "${SSH_TOOLS}/mktemp"
ln -s "$(command -v chmod)" "${SSH_TOOLS}/chmod"
ln -s "$(command -v rm)" "${SSH_TOOLS}/rm"
output=$(env -i PATH="${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run --ssh-key "${KEY}" 2>&1)
status=$?
expect_ok "dry-run with a real key"
assert_contains "a key does not harden ssh" "${output}" "authentication unchanged"
assert_not_contains "a key does not disable passwords" "${output}" "will disable root login"

printf '%s\n\n# comment\n%s extra\n' "${KEY}" "${KEY}" > "${WORK}/keyfile"
output=$(env -i PATH="${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run --ssh-key-file "${WORK}/keyfile" 2>&1)
status=$?
expect_ok "key file"
assert_contains "key file leaves sshd" "${output}" "authentication unchanged"

output=$(env -i PATH="${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run --ssh-key "ssh-ed25519 AAAA not-a-key" 2>&1) && status=0 || status=$?
if [[ "${status}" -eq 0 ]]; then
    fail "malformed key was accepted: ${output}"
fi
assert_contains "ssh-keygen rejects a bad key" "${output}" "ssh-keygen rejected it"

run_boot "${DEBIAN13}" --user cstest193c --harden-ssh --dry-run
expect_die "harden without a key" "No valid authorized key"
assert_contains "harden without a key changes nothing" "${output}" "Password login was not changed"

HOME_KEYS="${WORK}/home-cs"
mkdir -p "${HOME_KEYS}/.ssh"
printf '%s\n' "${KEY}" > "${HOME_KEYS}/.ssh/authorized_keys"
output=$(env -i PATH="${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --dry-run 2>&1)
status=$?
expect_ok "harden dry-run with a key"
assert_contains "harden writes the 00- drop-in" "${output}" "00-cs-server.conf"
assert_contains "harden keeps root key login" "${output}" "root login by key only"
assert_contains "harden reloads and does not restart" "${output}" "reload sshd, not restart"
assert_not_contains "harden does not require sudo" "${output}" "cannot use sudo"
assert_contains "harden dry-run changes nothing" "${output}" "Dry run: nothing was changed"

output=$(env -i PATH="${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --nopasswd-sudo --dry-run 2>&1)
status=$?
expect_ok "harden with nopasswd sudo"
assert_contains "nopasswd turns root ssh off" "${output}" "PermitRootLogin no"
assert_contains "nopasswd installs sudoers" "${output}" "NOPASSWD sudo"

run_boot "${DEBIAN13}" --user cstest193c --allow-users "root cs" --dry-run
expect_die "allow-users needs ssh hardening" "only used with --harden-ssh or --confirm-ssh"

run_boot "${DEBIAN13}" --user cstest193c --harden-ssh --allow-users "Root" --dry-run
expect_die "allow-users rejects a capital letter" "plain user names separated by single spaces"

run_boot "${DEBIAN13}" --user cstest193c --confirm-ssh --harden-ssh --dry-run
expect_die "confirm is not applied in the same command" "--confirm-ssh and --harden-ssh are separate commands"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_SSH_REVERT_AFTER=soon \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
expect_die "revert window must be a systemd interval" "Invalid CS_SSH_REVERT_AFTER"

run_boot "${DEBIAN13}" --user cstest193c --confirm-ssh --dry-run
expect_ok "confirm dry-run"
assert_contains "confirm would stop the timer" "${output}" "would stop cs-ssh-revert.timer"
assert_contains "confirm dry-run has no AllowUsers yet" "${output}" "no AllowUsers line"
assert_contains "confirm dry-run changes nothing" "${output}" "Dry run: nothing was changed"

ROOT_KEYS="${WORK}/root-keys"
mkdir -p "${ROOT_KEYS}"
cp "${KEY_DIR}/id_ed25519.pub" "${ROOT_KEYS}/authorized_keys"
output=$(env -i PATH="${SSH_TOOLS}:/usr/bin:/bin" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" CS_ROOT_AUTHORIZED_KEYS="${ROOT_KEYS}/authorized_keys" \
    SUDO_USER=cs CS_SSH_REVERT_AFTER=30s \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --allow-users "root" --dry-run 2>&1) && status=0 || status=$?
expect_die "allow-users must include the invoking user" "AllowUsers must include the user running this (cs)"

output=$(env -i PATH="${SSH_TOOLS}:/usr/bin:/bin" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" SUDO_USER=root \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --allow-users "root nosuchuserzz" --dry-run 2>&1) && status=0 || status=$?
expect_die "allow-users rejects a missing account" "AllowUsers: no such user nosuchuserzz"

mkdir -p "${WORK}/id-stub"
cat > "${WORK}/id-stub/id" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "${WORK}/id-stub/id"
output=$(env -i PATH="${WORK}/id-stub:${SSH_TOOLS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" CS_ROOT_AUTHORIZED_KEYS="${ROOT_KEYS}/authorized_keys" \
    SUDO_USER=cstest193c \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --dry-run 2>&1)
status=$?
expect_ok "default AllowUsers when both keys exist"
assert_contains "default AllowUsers lists root and the deploy user" "${output}" "AllowUsers root cstest193c"
assert_contains "pass 2 drop-in is part of harden" "${output}" "01-cs-hardening.conf"
assert_contains "harden starts the revert timer" "${output}" "cs-ssh-revert.timer"
assert_contains "harden leaves the port and firewall" "${output}" "The SSH port and the firewall stay as they are"
assert_contains "harden dry-run still changes nothing" "${output}" "Dry run: nothing was changed"

output=$(env -i PATH="${SSH_TOOLS}:/usr/bin:/bin" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DEPLOY_HOME="${HOME_KEYS}" CS_ROOT_AUTHORIZED_KEYS="${ROOT_KEYS}/authorized_keys" \
    SUDO_USER=root CS_SSH_REVERT_AFTER=30s \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --harden-ssh --allow-users "root" --dry-run 2>&1)
status=$?
expect_ok "explicit AllowUsers root"
assert_contains "explicit AllowUsers is echoed" "${output}" "AllowUsers root"
assert_contains "custom revert window is echoed" "${output}" "a 30s timer"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --regenerate-host-keys --dry-run 2>&1)
status=$?
expect_ok "host key flag is in the plan"
assert_contains "host key flag warns about the fingerprint" "${output}" "changed fingerprint"
assert_contains "host key flag names the client step" "${output}" "ssh-keygen -R"

# A piped script has no checkout beside it. The printed command must be a
# path that a later shell can still run, not a temp file.
cp "${ROOT}/ops/bootstrap-vps.sh" "${WORK}/bootstrap-vps.sh"
output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${WORK}/bootstrap-vps.sh" --user cstest193c --dry-run --no-install 2>&1)
status=$?
expect_ok "piped dry-run"
assert_contains "piped installer is persistent" "${output}" "/usr/local/lib/cs-server/install.sh"
assert_not_contains "piped installer is not a temp file" "${output}" "/tmp/"

run_boot "${DEBIAN13}" --user cstest193c --dry-run
# CS_BACKUP is in the environment of run_boot only if we pass it. The default
# inside the script is 1. Override by calling the script with the variable.
output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_BACKUP=0 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "CS_BACKUP=0" "${output}" "Backups: off (CS_BACKUP=0)"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_RESTART=0 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "CS_RESTART=0" "${output}" "Daily restart: off (CS_RESTART=0)"
assert_not_contains "CS_RESTART=0 is not also on" "${output}" "Daily restart: on"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --no-restart --dry-run 2>&1)
assert_contains "--no-restart" "${output}" "Daily restart: off (CS_RESTART=0)"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_RESTART=2 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
expect_die "bad CS_RESTART" "Invalid CS_RESTART"

output=$(env -i PATH="/var/empty" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --restart-only --dry-run 2>&1)
status=$?
expect_ok "--restart-only dry-run"
assert_contains "--restart-only installs the timer" "${output}" "Daily restart only: install the timer for cstest193c"
assert_contains "--restart-only changes nothing" "${output}" "Dry run: nothing was changed"
assert_not_contains "--restart-only does not run install.sh" "${output}" "Install command"
assert_not_contains "--restart-only does not install packages" "${output}" "podman uidmap"

output=$(env -i PATH="/var/empty" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --restart-only --no-restart --dry-run 2>&1)
status=$?
expect_ok "--restart-only --no-restart"
assert_contains "--restart-only can remove the timer" "${output}" "Daily restart only: remove the timer for cstest193c"

output=$(env -i PATH="/var/empty" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --restart-only --harden-ssh --dry-run 2>&1) && status=0 || status=$?
expect_die "--restart-only is not ssh hardening" "separate commands"

output=$(env -i PATH="/var/empty" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --restart-only --regenerate-host-keys --dry-run 2>&1) && status=0 || status=$?
expect_die "--restart-only is not host key regeneration" "separate commands"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_REBOOT_PORTS="27015 27016 27999" \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
status=$?
expect_ok "custom reboot ports"
assert_contains "custom reboot ports are accepted" "${output}" "Idle reboot:"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_REBOOT_PORTS=nope \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
expect_die "bad reboot port" "Invalid CS_REBOOT_PORTS"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_FASTDL=1 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "FastDL opens its port" "${output}" "fastdl 27080/tcp"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_DOD=1 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
status=$?
expect_ok "CS_DOD=1 dry-run"
assert_contains "dod firewall port" "${output}" "game 27015/udp, dod 27016/udp"
assert_contains "dod unit is its own install" "${output}" "CS_GAME=dod"
assert_contains "dod listens on 27016" "${output}" "CS_PORT=27016"
assert_contains "dod starts in pub" "${output}" "CS_DOD_MODE=pub"
dod_installs=$(grep -c 'CS_GAME=dod' <<< "${output}" || true)
assert_eq "one Day of Defeat install command" "1" "${dod_installs}"
if grep -q 'CS_MODE=' <<< "${output}"; then
    fail "the Day of Defeat install inherited CS_MODE: ${output}"
fi
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_eq "CS and Day of Defeat each get a command" "2" "${#install_cmds[@]}"
assert_not_contains "pub default is not passed to Counter-Strike" "${install_cmds[0]}" "CS_DOD_MODE="
case "${install_cmds[1]}" in
    *'-u CS_DOD_MODE'*'CS_DOD_MODE=pub'*) ;;
    *) fail "Day of Defeat command must clear CS_DOD_MODE and then set pub: ${install_cmds[1]}" ;;
esac

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dod --dry-run 2>&1)
status=$?
expect_ok "--dod dry-run"
assert_contains "--dod is CS_DOD=1" "${output}" "dod 27016/udp"

# An inherited DoD mode used to reach the Counter-Strike install.sh, which
# exits when CS_DOD_MODE is set for any game other than Day of Defeat.
output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    CS_DOD_MODE=match CS_DOD_PASSWORD=scrim \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dod --dry-run 2>&1)
status=$?
expect_ok "DoD mode stays on the DoD install"
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_eq "mode leak: two install commands" "2" "${#install_cmds[@]}"
assert_not_contains "Counter-Strike command has no CS_DOD_MODE value" "${install_cmds[0]}" "CS_DOD_MODE="
assert_contains "Counter-Strike command clears CS_DOD_MODE" "${install_cmds[0]}" "-u CS_DOD_MODE"
assert_not_contains "Counter-Strike command has no CS_DOD_PASSWORD value" "${install_cmds[0]}" "CS_DOD_PASSWORD="
assert_contains "Counter-Strike command clears CS_DOD_PASSWORD" "${install_cmds[0]}" "-u CS_DOD_PASSWORD"
case "${install_cmds[1]}" in
    *'-u CS_DOD_MODE'*'CS_DOD_MODE=match'*'CS_DOD_PASSWORD=scrim'*) ;;
    *) fail "Day of Defeat command must set the mode after clearing it: ${install_cmds[1]}" ;;
esac

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_DOD_MODE=match \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
status=$?
expect_ok "inherited CS_DOD_MODE without --dod still plans Counter-Strike"
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_eq "no second install without --dod" "1" "${#install_cmds[@]}"
assert_not_contains "inherited mode is not passed to Counter-Strike" "${install_cmds[0]}" "CS_DOD_MODE="
assert_contains "inherited mode is cleared" "${install_cmds[0]}" "-u CS_DOD_MODE"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_DOD=yes \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
expect_die "bad CS_DOD" "Invalid CS_DOD"

# --- Test server beside the stable one ------------------------------------
boot_env() {
    output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 "$@" \
        "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
}
boot_env CS_TEST=1 CS_SERVER_VERSION=1.4.2
expect_ok "CS_TEST=1 dry-run"
assert_contains "test server firewall port" "${output}" "test 27017/udp"
assert_contains "test server plan names its unit" "${output}" "unit cs-server-test"
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_eq "stable and test each get a command" "2" "${#install_cmds[@]}"
assert_not_contains "stable install is not the test instance" "${install_cmds[0]}" "CS_INSTANCE=test"
assert_contains "stable install keeps its release" "${install_cmds[0]}" "CS_SERVER_VERSION=1.4.2"
assert_contains "test install is instance test" "${install_cmds[1]}" "CS_INSTANCE=test"
assert_contains "test install listens on 27017" "${install_cmds[1]}" "CS_PORT=27017"
assert_contains "test install runs the main image" "${install_cmds[1]}" \
    "CS_SERVER_IMAGE=ghcr.io/kevintcoughlin/cs-server:main"
assert_contains "test install names the server" "${install_cmds[1]}" 'CS_HOSTNAME=ScoutzKnivez\ \[TEST\]'
assert_not_contains "test install does not take the stable version" "${install_cmds[1]}" "CS_SERVER_VERSION="

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --test-server --dod --dry-run 2>&1) && status=0 || status=$?
expect_ok "--test-server with --dod"
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_eq "three install commands with DoD and a test server" "3" "${#install_cmds[@]}"
assert_contains "--test-server is CS_TEST=1" "${install_cmds[2]}" "CS_INSTANCE=test"
assert_contains "all three game ports are open" "${output}" "game 27015/udp, dod 27016/udp, test 27017/udp"

boot_env CS_TEST=1 CS_TEST_GSLT=0123456789abcdef0123456789ABCDEF CS_GSLT=fedcba9876543210fedcba9876543210
expect_ok "test server with its own token"
mapfile -t install_cmds < <(grep -F 'runuser -u' <<< "${output}")
assert_contains "stable keeps its token" "${install_cmds[0]}" "CS_GSLT=fedcba9876543210fedcba9876543210"
assert_contains "test server gets its own token" "${install_cmds[1]}" "CS_GSLT=0123456789abcdef0123456789ABCDEF"

boot_env CS_TEST=1 CS_TEST_PORT=27016
expect_die "test port on the movement port" "Test server port 27016 is taken"
boot_env CS_TEST=1 CS_TEST_PORT=27015
expect_die "test port on the stable port" "Test server port 27015 is taken"
boot_env CS_TEST=1 'CS_TEST_HOSTNAME=x"; quit'
expect_die "test server name with quotes" "Invalid CS_TEST_HOSTNAME"
boot_env CS_TEST=1 'CS_TEST_IMAGE=ghcr.io/x/y:main; rm'
expect_die "test image with a shell word" "Invalid CS_TEST_IMAGE"
boot_env CS_TEST=yes
expect_die "bad CS_TEST" "Invalid CS_TEST"
boot_env
expect_ok "no test server by default"
assert_not_contains "no test port by default" "${output}" "27017"

output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_DOD=1 CS_PORT=27016 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1) && status=0 || status=$?
expect_die "dod port clashes with CS" "same as CS_PORT"

# firewalld that is already running wins over a ufw binary.
cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/sh
case "$*" in
    *firewalld*) exit 0 ;;
    *) exit 1 ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' > "${STUBS}/ufw"
chmod +x "${STUBS}/systemctl" "${STUBS}/ufw"
output=$(env -i PATH="${STUBS}" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "running firewalld is left in place" "${output}" "Firewall: firewalld, SSH 22/tcp"
assert_contains "firewalld still reloads the query-flood unit" "${output}" "Firewall reload: systemctl reload cs-server-firewall"
assert_not_contains "firewalld does not reload the drop-policy unit" "${output}" "cs-server-input"

# ufw, when firewalld is not running, is used instead of a second filter.
cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "${STUBS}/systemctl"
output=$(env -i PATH="${STUBS}" CS_OS_RELEASE="${UBUNTU}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
assert_contains "ufw is used when it is installed" "${output}" "Firewall: ufw, SSH 22/tcp"
assert_not_contains "ufw does not also install the drop policy" "${output}" "Firewall: nftables"
assert_contains "ufw still reloads the query-flood unit" "${output}" "Firewall reload: systemctl reload cs-server-firewall"
assert_not_contains "ufw does not reload the drop-policy unit" "${output}" "cs-server-input"

# The real run (below the dry-run exit) installs curl before it writes
# firewall files, and pulls network-online in before install.sh.
main=$(awk 'found { print } $0 == "parse_args \"$@\"" { found = 1 }' "${ROOT}/ops/bootstrap-vps.sh")
step_at() {
    local name="$1" n
    n=$(printf '%s\n' "${main}" | grep -n -x "${name}" | head -1 | cut -d: -f1)
    [[ -n "${n}" ]] || fail "main does not call ${name}"
    printf '%s\n' "${n}"
}
curl_at=$(step_at ensure_curl)
fw_at=$(step_at apply_firewall)
boot_at=$(step_at enable_network_online)
install_at=$(step_at run_installer)
if ((curl_at >= fw_at || fw_at >= boot_at || boot_at >= install_at)); then
    fail "bootstrap call order: ensure_curl=${curl_at} apply_firewall=${fw_at} enable_network_online=${boot_at} run_installer=${install_at}"
fi

installer_body=$(awk '/^run_installer\(\)/,/^}/' "${ROOT}/ops/bootstrap-vps.sh")
assert_contains "the install step installs the daily restart" "${installer_body}" "install_daily_restart"

printf 'bootstrap tests passed\n'
