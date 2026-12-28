#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# One-time setup for a fresh KVM VPS, then the existing installer.
#
#   sudo apt-get update
#   sudo apt-get install -y ca-certificates curl
#   curl -fsSL https://raw.githubusercontent.com/KevinTCoughlin/cs-server/main/ops/bootstrap-vps.sh \
#     | sudo bash -s -- --ssh-key "ssh-ed25519 AAAA... you@host"
#
# A minimal image (RackNerd's Debian 13) has apt and no curl. The two apt
# lines above are how this file is fetched. Running the file itself installs
# ca-certificates and curl before it downloads anything else.
#
# Idempotent: a second run creates nothing that is already there, and reloads
# the nftables units so a newly added port is applied. --dry-run prints the
# plan and changes nothing (this is what CI runs in a container).
#
# Hosts:
#   Debian 13     distro Podman 5 (recommended)
#   Ubuntu 24.04  distro Podman 4.9 (Quadlet works; no health-gated rollback)
#   Debian 12     distro Docker (distro Podman is 4.3, older than Quadlet)
#
# What it does, as root:
#   1. Create a deploy user (default cs; --user / CS_DEPLOY_USER)
#   2. Install an SSH public key (--ssh-key, --ssh-key-file, CS_SSH_PUBLIC_KEY)
#   3. Leave SSH authentication as the VPS image set it. --harden-ssh is a
#      later, separate step: it refuses to run until an authorized key is
#      present (the deploy user, or root), writes sshd_config.d/00-cs-server.conf
#      (first match wins, so it beats a provider 99-ctrl.conf), aligns active
#      directives in sshd_config, and reloads sshd only after sshd -t and
#      sshd -T agree. It does not restart sshd. Root key login stays
#      (PermitRootLogin prohibit-password). It does not require sudo: a
#      locked password is normal, and root's key is the admin path.
#      The same step writes sshd_config.d/01-cs-hardening.conf (verbose
#      logging, no SHA-1 MACs, optional AllowUsers). That file does not
#      change login methods, the SSH port, or the firewall. --allow-users
#      sets AllowUsers. It refuses a list that omits the user running the
#      script or names an account that does not exist. When the flag is
#      omitted and both root and the deploy user have a key, the list is
#      those two. After a successful reload, cs-ssh-revert.timer restores
#      the previous sshd config (default 5 minutes, CS_SSH_REVERT_AFTER)
#      unless a new session runs --confirm-ssh. A failed sshd -t or sshd -T
#      still restores immediately and does not reload.
#      --nopasswd-sudo is opt-in. With --harden-ssh it also sets
#      PermitRootLogin no, and only after NOPASSWD sudo for the deploy user
#      actually works. --regenerate-host-keys is off unless passed. It backs
#      up template-baked host keys, generates new ones, and reloads sshd.
#      Clients then see a different fingerprint.
#   4. Install ca-certificates and curl when either is missing. Install
#      Podman or Docker from the distro, after reading the Podman version
#      when Podman is already installed
#   5. Enable unattended-upgrades (Automatic-Reboot false) and fail2ban's
#      sshd jail: systemd journal, nftables, maxretry 5, bans of 1h that
#      double up to 1w. Install /etc/sysctl.d/60-cs-server.conf,
#      61-cs-hardening.conf and 62-cs-hardening-extra.conf (sysrq and
#      log_martians stay commented in 62). Install a modprobe blacklist,
#      needrestart in list-only mode, an apt hook that sets
#      /var/run/reboot-required when PID 1 or a user manager is still on
#      old libraries, auditd rules, debsums and apt-show-versions, and
#      tighter modes on crontab, sshd_config, sudoers.d and /root.
#      Install cs-reboot-if-idle, which reboots for a pending kernel update
#      only when no human is on a game port and no SSH session is open.
#   6. Install the query-flood nftables unit and reload it, so a second run
#      picks up new ports. Allow SSH, 27015/udp and 27016/udp (the movement
#      server, which this script does not install), plus the FastDL port when
#      CS_FASTDL=1, with nftables, or with
#      ufw when ufw is installed, or with firewalld when firewalld is already
#      running. The nftables input policy is reloaded with the query-flood unit
#   7. loginctl enable-linger for the deploy user. On Podman, also
#      systemctl add-wants multi-user.target network-online.target: rootless
#      Quadlets wait for network-online, and with linger that wait runs out
#      the network-online timeout when nothing else pulls the target into boot
#   8. Run install.sh as that user (CS_BACKUP=1 unless CS_BACKUP=0).
#      CS_DOD_MODE and CS_DOD_PASSWORD are passed only to the Day of Defeat
#      install. An inherited value is removed from the Counter-Strike install,
#      which exits when it sees one
#      --test-server (CS_TEST=1) runs install.sh a third time for a test
#      server: instance "test" on 27017/udp from the image CI publishes for
#      main, named "ScoutzKnivez [TEST]". The image rollout keeps it on main
#      and the stable server on releases (channel= in update.units).
#      The same step installs a weekly image prune (Sundays 05:30
#      America/Los_Angeles). It drops dangling images and unused registry
#      images older than 14 days, and keeps localhost builds plus the newest
#      previous release tag. CS_UPDATE=0 removes that timer with the rollout
#      --sandbox (CS_SANDBOX=1) runs ops/sandbox/apply-sandbox.sh after the
#      firewall and audit steps: Quadlet drop-ins, an egress filter for the
#      game user, and audit exec alerts. A second run that finds the same
#      files does not restart a server. A server with players is not restarted
#   9. Install a systemd user timer that restarts each game server at 05:00
#      America/Los_Angeles, and every 20 minutes until 08:00, when A2S_INFO
#      reports no human players (CS_RESTART=1 unless CS_RESTART=0).
#      --restart-only does this step and nothing else
#
# --no-install does the host setup and prints an install.sh command whose
# path still exists after this process exits (/usr/local/lib/cs-server/install.sh
# when the script was piped in). --harden-ssh only changes sshd (and, with
# --nopasswd-sudo, the sudoers drop-in). --regenerate-host-keys during a full
# run also replaces host keys; with --no-install the game server is not
# restarted. A second run does not regenerate keys unless the flag is passed
# again, and passing it again changes the fingerprint again.
# A machine with under about 1.8 GB of RAM and no swap gets a 1 GiB swap file.
# Ubuntu's unprivileged-user-namespace restriction is relaxed when it is on,
# which rootless Podman needs.
#
# Tests point CS_OS_RELEASE at a fake os-release file and CS_DEPLOY_HOME at a
# home directory that is not the real account. CS_BOOTSTRAP_CALL names one
# test hook and the script exits after it: install_fail2ban_jails
# (CS_FAIL2BAN_DIR, not under /etc), check_allow_users, resolve_allow_users,
# render_ssh_pass2, install_perms (CS_PERMS_ROOT), render_audit_rules
# (CS_AUDIT_ROOT), retire_same_file, install_test_units_line
# (CS_UPDATE_UNITS_FILE under CS_DEPLOY_HOME). A leaked hook variable cannot write
# under /etc or /root.
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/KevinTCoughlin/cs-server/main"
DEPLOY_USER="${CS_DEPLOY_USER:-cs}"
SSH_KEY="${CS_SSH_PUBLIC_KEY:-}"
SSH_KEY_FILE=""
DRY_RUN=0
RUN_INSTALL=1
HARDEN_SSH=0
CONFIRM_SSH=0
NOPASSWD_SUDO=0
REGEN_HOST_KEYS=0
ALLOW_USERS=""
ALLOW_USERS_EXPLICIT=0
SSH_REVERT_AFTER="${CS_SSH_REVERT_AFTER:-5min}"
SSH_REVERT_UNIT=cs-ssh-revert
INSTALLER_STORE="/usr/local/lib/cs-server/install.sh"
if [[ -z "${CS_BACKUP+x}" ]]; then
    CS_BACKUP=1
fi
if [[ -z "${CS_RESTART+x}" ]]; then
    CS_RESTART=1
fi
if [[ -z "${CS_UPDATE+x}" ]]; then
    CS_UPDATE=1
fi
RESTART_ONLY=0
FASTDL="${CS_FASTDL:-0}"
GAME_PORT="${CS_PORT:-27015}"
# Day of Defeat beside Counter-Strike: its own install on 27016/udp.
DOD="${CS_DOD:-0}"
DOD_PORT="${CS_DOD_PORT:-27016}"
# install.sh exits when these are set for any game other than Day of Defeat.
# Every install.sh invocation clears them; the Day of Defeat environment sets
# them again afterwards. GNU env applies -u before NAME=VALUE.
DOD_SCOPED_VARS=(CS_DOD_MODE CS_DOD_PASSWORD)
FASTDL_PORT="${CS_FASTDL_PORT:-27080}"
# A test server beside the stable one: what the community tries before a
# release. Its own instance (cs-server-test), port, config and state volume.
TEST_SERVER="${CS_TEST:-0}"
TEST_PORT="${CS_TEST_PORT:-27017}"
TEST_IMAGE="${CS_TEST_IMAGE:-ghcr.io/kevintcoughlin/cs-server:main}"
TEST_HOSTNAME="${CS_TEST_HOSTNAME:-ScoutzKnivez [TEST]}"
# Quadlet drop-ins, egress filter and exec alerts. Off unless requested:
# applying it is a host change, and a later bootstrap should not do it by surprise.
CS_SANDBOX="${CS_SANDBOX:-0}"
SSH_KEYS=()
ENGINE=""
ENGINE_WHY=""
FIREWALL=""
SSH_PORT=22
OPS_CACHE=""
TMP_INSTALLER=""

info() { printf '\033[1;34m[info]\033[0m  %s\n' "$1"; }
ok() { printf '\033[1;32m[ok]\033[0m    %s\n' "$1"; }
warn() { printf '\033[1;33m[warn]\033[0m  %s\n' "$1"; }
error() { printf '\033[1;31m[error]\033[0m %s\n' "$1" >&2; exit 1; }

cleanup() {
    if [[ -n "${TMP_INSTALLER}" ]]; then
        rm -f "${TMP_INSTALLER}"
    fi
    if [[ -n "${OPS_CACHE}" ]]; then
        rm -rf "${OPS_CACHE}"
    fi
}
trap cleanup EXIT

usage() {
    local line
    while IFS= read -r line; do
        printf '%s\n' "${line}"
    done <<EOF
Usage: bootstrap-vps.sh [options]

Prepare a fresh Debian 13, Debian 12 or Ubuntu 24.04 VPS and run install.sh
as an unprivileged user. Run it as root. --dry-run prints the plan.

Options:
  --user NAME         Deploy user (default: cs, or CS_DEPLOY_USER)
  --ssh-key KEY       OpenSSH public key for that user (or CS_SSH_PUBLIC_KEY)
  --ssh-key-file PATH File of public keys (one per line)
  --no-install        Set the host up and print a lasting install.sh command
  --no-backup         Do not install daily state-volume backups (CS_BACKUP=0)
  --no-restart        Do not install the daily idle-restart timer (CS_RESTART=0)
  --no-update         Do not install the daily image rollout or the weekly
                      image prune (CS_UPDATE=0)
  --restart-only      Install or remove only that timer, for an existing user
  --dod               Also install Day of Defeat on 27016/udp (CS_DOD=1)
  --test-server       Also run a test server on 27017/udp from main (CS_TEST=1);
                      the stable server then follows releases
  --sandbox           Quadlet drop-ins, egress filter and exec alerts
                      (CS_SANDBOX=1). Does not restart a server that has players
  --harden-ssh        Password SSH off, root key login kept, plus the
                      pass-2 sshd drop-in. A timer restores sshd unless
                      --confirm-ssh runs from a new session
  --allow-users LIST  Space-separated AllowUsers names. Only with
                      --harden-ssh or --confirm-ssh. Refuses a list that
                      omits the invoking user or names a missing account.
                      When omitted and both root and the deploy user have
                      a key, the list is those two
  --confirm-ssh       Keep the sshd change: stop the revert timer. Run
                      this from a new session, with the same --allow-users
  --nopasswd-sudo     Let the deploy user sudo without a password. With
                      --harden-ssh, also turn root SSH login off
  --regenerate-host-keys
                      Replace SSH host keys (off by default). Clients see a
                      new fingerprint. With --no-install the game is not
                      restarted
  --dry-run           Print what would be done; change nothing
  --help              Show this help

SSH logins are not changed unless you pass --harden-ssh. Before that, from a
second terminal, confirm a key login (ssh <user>@<host>, or ssh root@<host>
when the deploy user's password is locked). --harden-ssh does not need sudo.
Root key login stays the admin path unless you also pass --nopasswd-sudo.
After --harden-ssh reloads sshd, open a new session and run --confirm-ssh
before the revert timer (default 5 minutes) puts the previous sshd config
back. CS_SSH_REVERT_AFTER changes that window (for example 5min or 30s).

Environment (passed through to install.sh when set):
  CS_SERVER_VERSION, CS_SERVER_IMAGE, CS_PIN_DIGEST, CS_PORT, CS_FASTDL,
  CS_FASTDL_PORT, CS_MODE, CS_BOTS, CS_PROFILE, SERVER_IP, CS_RCON, CS_GAME,
  CS_INSTANCE, CS_BACKUP (default 1), CS_RESTART (default 1), CS_SSH_PORT,
  CS_DOD, CS_DOD_PORT, CS_DOD_GSLT, CS_GSLT, CS_REBOOT_PORTS
  CS_TEST, CS_TEST_PORT (27017), CS_TEST_IMAGE (cs-server:main),
  CS_TEST_HOSTNAME ("ScoutzKnivez [TEST]"), CS_TEST_GSLT (its own token),
  CS_SANDBOX (0; 1 with --sandbox)
  CS_DOD_MODE (pub or match) and CS_DOD_PASSWORD are Day of Defeat only.
  They are removed from the Counter-Strike install.
  CS_PIN_DIGEST=0 leaves the Quadlet image on a tag. The default resolves
  the pulled image's digest and writes Image=name:tag@sha256:...
  CS_REBOOT_PORTS replaces the idle-reboot port list (default: the game
  ports this install knows, plus 27015, 27016 and 27017).
EOF
    return 0
}

# Directory of this file when it was executed from the checkout. Empty when
# the script was piped into bash (curl | bash), which downloads siblings.
script_dir() {
    local src="${BASH_SOURCE[0]}"
    case "${src}" in
        */bootstrap-vps.sh | bootstrap-vps.sh) ;;
        *)
            printf '\n'
            return 0
            ;;
    esac
    if [[ "${src}" == */* ]]; then
        printf '%s\n' "${src%/*}"
    else
        printf '%s\n' "."
    fi
}

version_ge() {
    local left="$1" right="$2" li ri
    while [[ -n "${left}" || -n "${right}" ]]; do
        li="${left%%.*}"
        ri="${right%%.*}"
        if [[ "${left}" == *.* ]]; then left="${left#*.}"; else left=""; fi
        if [[ "${right}" == *.* ]]; then right="${right#*.}"; else right=""; fi
        li="${li%%[^0-9]*}"
        ri="${ri%%[^0-9]*}"
        li="${li:-0}"
        ri="${ri:-0}"
        if ((10#${li} > 10#${ri})); then return 0; fi
        if ((10#${li} < 10#${ri})); then return 1; fi
    done
    return 0
}

podman_cli_version() {
    local raw=""
    raw=$(podman version --format '{{.Version}}' 2>/dev/null || true)
    if [[ ! "${raw}" =~ ^[0-9]+\.[0-9]+ ]]; then
        raw=$(podman --version 2>/dev/null || true)
    fi
    if [[ "${raw}" =~ ([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

load_os() {
    local file="${CS_OS_RELEASE:-/etc/os-release}" line key value
    [[ -r "${file}" ]] || error "Cannot read ${file}"
    ID=""
    VERSION_ID=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        case "${line}" in
            ID=* | VERSION_ID=*) ;;
            *) continue ;;
        esac
        key="${line%%=*}"
        value="${line#*=}"
        value="${value%\"}"
        value="${value#\"}"
        value="${value%\'}"
        value="${value#\'}"
        case "${key}" in
            ID) ID="${value}" ;;
            VERSION_ID) VERSION_ID="${value}" ;;
        esac
    done < "${file}"
    [[ -n "${ID}" && -n "${VERSION_ID}" ]] || error "${file} has no ID or VERSION_ID"
}

valid_port() {
    local name="$1" value="$2" min="$3"
    if [[ ! "${value}" =~ ^[0-9]+$ ]] || ((10#${value} < min || 10#${value} > 65535)); then
        error "Invalid ${name}: ${value}"
    fi
}

validate_ssh_key() {
    local key="$1" tmp=""
    if [[ "${key}" == *$'\n'* || "${key}" == *$'\r'* ]]; then
        error "An SSH public key must be a single line"
    fi
    command -v ssh-keygen >/dev/null 2>&1 || error "ssh-keygen is required to check an SSH public key"
    tmp=$(mktemp)
    chmod 600 "${tmp}"
    printf '%s\n' "${key}" > "${tmp}"
    if ! ssh-keygen -l -f "${tmp}" >/dev/null 2>&1; then
        rm -f "${tmp}"
        error "Not an OpenSSH public key (ssh-keygen rejected it): ${key:0:40}"
    fi
    rm -f "${tmp}"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=1; shift ;;
            --no-install) RUN_INSTALL=0; shift ;;
            --no-backup) CS_BACKUP=0; shift ;;
            --no-restart) CS_RESTART=0; shift ;;
            --no-update) CS_UPDATE=0; shift ;;
            --restart-only) RESTART_ONLY=1; shift ;;
            --dod) DOD=1; shift ;;
            --test-server) TEST_SERVER=1; shift ;;
            --sandbox) CS_SANDBOX=1; shift ;;
            --harden-ssh) HARDEN_SSH=1; shift ;;
            --confirm-ssh) CONFIRM_SSH=1; shift ;;
            --nopasswd-sudo) NOPASSWD_SUDO=1; shift ;;
            --regenerate-host-keys) REGEN_HOST_KEYS=1; shift ;;
            --allow-users)
                [[ $# -ge 2 ]] || error "--allow-users needs a list of user names"
                [[ -n "$2" ]] || error "--allow-users needs a list of user names"
                ALLOW_USERS="$2"
                ALLOW_USERS_EXPLICIT=1
                shift 2
                ;;
            --user)
                [[ $# -ge 2 ]] || error "--user needs a name"
                DEPLOY_USER="$2"
                shift 2
                ;;
            --ssh-key)
                [[ $# -ge 2 ]] || error "--ssh-key needs a key"
                SSH_KEY="$2"
                shift 2
                ;;
            --ssh-key-file)
                [[ $# -ge 2 ]] || error "--ssh-key-file needs a path"
                SSH_KEY_FILE="$2"
                shift 2
                ;;
            --help | -h) usage; exit 0 ;;
            *) error "Unknown option: $1" ;;
        esac
    done
}

collect_keys() {
    local line
    SSH_KEYS=()
    if [[ -n "${SSH_KEY}" ]]; then
        validate_ssh_key "${SSH_KEY}"
        SSH_KEYS+=("${SSH_KEY}")
    fi
    if [[ -n "${SSH_KEY_FILE}" ]]; then
        [[ -r "${SSH_KEY_FILE}" ]] || error "Cannot read ${SSH_KEY_FILE}"
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            [[ -z "${line}" || "${line}" == \#* ]] && continue
            validate_ssh_key "${line}"
            SSH_KEYS+=("${line}")
        done < "${SSH_KEY_FILE}"
    fi
}

validate() {
    if [[ "${DEPLOY_USER}" == "root" ]]; then
        error "The deploy user must be an unprivileged account, not root"
    fi
    if [[ ! "${DEPLOY_USER}" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then
        error "Invalid deploy user: ${DEPLOY_USER} (a lowercase letter, then lowercase letters, digits or hyphens)"
    fi
    if [[ "${CS_BACKUP}" != "0" && "${CS_BACKUP}" != "1" ]]; then
        error "Invalid CS_BACKUP: ${CS_BACKUP} (expected 0 or 1)"
    fi
    if [[ "${CS_RESTART}" != "0" && "${CS_RESTART}" != "1" ]]; then
        error "Invalid CS_RESTART: ${CS_RESTART} (expected 0 or 1)"
    fi
    if [[ "${CS_UPDATE}" != "0" && "${CS_UPDATE}" != "1" ]]; then
        error "Invalid CS_UPDATE: ${CS_UPDATE} (expected 0 or 1)"
    fi
    if [[ "${RESTART_ONLY}" == "1" && "${HARDEN_SSH}" == "1" ]]; then
        error "--restart-only and --harden-ssh are separate commands"
    fi
    if [[ "${RESTART_ONLY}" == "1" && "${REGEN_HOST_KEYS}" == "1" ]]; then
        error "--restart-only and --regenerate-host-keys are separate commands"
    fi
    if [[ "${RESTART_ONLY}" == "1" && "${NOPASSWD_SUDO}" == "1" ]]; then
        error "--restart-only and --nopasswd-sudo are separate commands"
    fi
    if [[ "${RESTART_ONLY}" == "1" && "${CONFIRM_SSH}" == "1" ]]; then
        error "--restart-only and --confirm-ssh are separate commands"
    fi
    if [[ "${CONFIRM_SSH}" == "1" && "${HARDEN_SSH}" == "1" ]]; then
        error "--confirm-ssh and --harden-ssh are separate commands"
    fi
    if [[ "${CONFIRM_SSH}" == "1" && "${REGEN_HOST_KEYS}" == "1" ]]; then
        error "--confirm-ssh and --regenerate-host-keys are separate commands"
    fi
    if [[ "${CONFIRM_SSH}" == "1" && "${NOPASSWD_SUDO}" == "1" ]]; then
        error "--confirm-ssh and --nopasswd-sudo are separate commands"
    fi
    if [[ "${ALLOW_USERS_EXPLICIT}" == "1" && "${HARDEN_SSH}" != "1" && "${CONFIRM_SSH}" != "1" ]]; then
        error "--allow-users is only used with --harden-ssh or --confirm-ssh"
    fi
    if [[ "${ALLOW_USERS_EXPLICIT}" == "1" ]]; then
        validate_allow_users_syntax "${ALLOW_USERS}"
    fi
    # One calendar expression for the update timer's OnCalendar= line. A
    # newline would add lines to the timer unit (Unit=, another section).
    if [[ -n "${CS_UPDATE_CALENDAR:-}" ]]; then
        local calendar_re='^[A-Za-z0-9 *:,./~_+-]{1,200}$'
        if [[ ! "${CS_UPDATE_CALENDAR}" =~ ${calendar_re} ]]; then
            error "Invalid CS_UPDATE_CALENDAR: ${CS_UPDATE_CALENDAR@Q} (one systemd calendar expression, e.g. '*-*-* 04:15:00 America/Los_Angeles')"
        fi
        if command -v systemd-analyze >/dev/null 2>&1 &&
            ! systemd-analyze calendar "${CS_UPDATE_CALENDAR}" >/dev/null 2>&1; then
            error "Invalid CS_UPDATE_CALENDAR: ${CS_UPDATE_CALENDAR@Q} (systemd-analyze calendar refused it)"
        fi
    fi
    if [[ ! "${SSH_REVERT_AFTER}" =~ ^[1-9][0-9]*(s|min|h)$ ]]; then
        error "Invalid CS_SSH_REVERT_AFTER: ${SSH_REVERT_AFTER} (expected 5min, 30s, or 1h)"
    fi
    if [[ -n "${CS_REBOOT_PORTS:-}" ]]; then
        local reboot_port
        local -a reboot_ports=()
        read -r -a reboot_ports <<< "${CS_REBOOT_PORTS}"
        for reboot_port in "${reboot_ports[@]}"; do
            valid_port CS_REBOOT_PORTS "${reboot_port}" 1
        done
    fi
    if [[ "${FASTDL}" != "0" && "${FASTDL}" != "1" ]]; then
        error "Invalid CS_FASTDL: ${FASTDL} (expected 0 or 1)"
    fi
    if [[ "${DOD}" != "0" && "${DOD}" != "1" ]]; then
        error "Invalid CS_DOD: ${DOD} (expected 0 or 1)"
    fi
    valid_port CS_PORT "${GAME_PORT}" 1024
    valid_port CS_DOD_PORT "${DOD_PORT}" 1024
    if [[ "${DOD}" == "1" && "${DOD_PORT}" == "${GAME_PORT}" ]]; then
        error "Day of Defeat port ${DOD_PORT} is the same as CS_PORT. Counter-Strike keeps ${GAME_PORT}; set CS_DOD_PORT to another port."
    fi
    if [[ -n "${CS_DOD_MODE:-}" && "${CS_DOD_MODE}" != "pub" && "${CS_DOD_MODE}" != "match" ]]; then
        error "Invalid CS_DOD_MODE: ${CS_DOD_MODE} (expected pub or match)"
    fi
    if [[ -n "${CS_DOD_GSLT:-}" && ! "${CS_DOD_GSLT}" =~ ^[A-Fa-f0-9]{32}$ ]]; then
        error "Invalid CS_DOD_GSLT: expected a 32-character hex Steam game server token for app 30"
    fi
    if [[ -n "${CS_GSLT:-}" && ! "${CS_GSLT}" =~ ^[A-Fa-f0-9]{32}$ ]]; then
        error "Invalid CS_GSLT: expected a 32-character hex Steam game server token"
    fi
    if [[ -n "${CS_DOD_PASSWORD:-}" && ! "${CS_DOD_PASSWORD}" =~ ^[A-Za-z0-9!@#^*_=+.-]{1,32}$ ]]; then
        error "Invalid CS_DOD_PASSWORD: use 1 to 32 characters from letters, digits, and !@#^*_=+.-"
    fi
    valid_port CS_FASTDL_PORT "${FASTDL_PORT}" 1024
    if [[ "${TEST_SERVER}" != "0" && "${TEST_SERVER}" != "1" ]]; then
        error "Invalid CS_TEST: ${TEST_SERVER} (expected 0 or 1)"
    fi
    if [[ "${CS_SANDBOX}" != "0" && "${CS_SANDBOX}" != "1" ]]; then
        error "Invalid CS_SANDBOX: ${CS_SANDBOX} (expected 0 or 1)"
    fi
    valid_port CS_TEST_PORT "${TEST_PORT}" 1024
    if [[ "${TEST_SERVER}" == "1" ]]; then
        if [[ "${TEST_PORT}" == "${GAME_PORT}" || "${TEST_PORT}" == "27016" ]] ||
            [[ "${DOD}" == "1" && "${TEST_PORT}" == "${DOD_PORT}" ]]; then
            error "Test server port ${TEST_PORT} is taken (Counter-Strike ${GAME_PORT}, movement 27016$([[ "${DOD}" == "1" ]] && printf ', Day of Defeat %s' "${DOD_PORT}")); set CS_TEST_PORT"
        fi
        if [[ ! "${TEST_IMAGE}" =~ ^[a-z0-9][a-z0-9./_-]*(:[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{64})?$ ]]; then
            error "Invalid CS_TEST_IMAGE: ${TEST_IMAGE}"
        fi
        local hostname_re='^[][A-Za-z0-9 ()|#!.,:@&+_-]{1,63}$'
        if [[ ! "${TEST_HOSTNAME}" =~ ${hostname_re} ]]; then
            error "Invalid CS_TEST_HOSTNAME: ${TEST_HOSTNAME} (1 to 63 letters, digits, spaces and []()|#!.,:@&+_-)"
        fi
        if [[ -n "${CS_TEST_GSLT:-}" && ! "${CS_TEST_GSLT}" =~ ^[A-Fa-f0-9]{32}$ ]]; then
            error "Invalid CS_TEST_GSLT: expected a 32-character hex Steam game server token for app 10"
        fi
    fi
    if [[ -n "${CS_SSH_PORT:-}" ]]; then
        valid_port CS_SSH_PORT "${CS_SSH_PORT}" 1
    fi
    collect_keys
}

choose_engine() {
    case "${ID}:${VERSION_ID}" in
        debian:13 | debian:13.*)
            ENGINE="podman"
            ENGINE_WHY="Debian 13 ships Podman 5"
            ;;
        ubuntu:24.04 | ubuntu:24.04.*)
            ENGINE="podman"
            ENGINE_WHY="Ubuntu 24.04 ships Podman 4.9; health-gated auto-update rollback needs Podman 5"
            ;;
        debian:12 | debian:12.*)
            ENGINE="docker"
            ENGINE_WHY="Debian 12's Podman is 4.3, older than Quadlet (4.4)"
            ;;
        *)
            error "This bootstrap supports Debian 13 (Podman 5), Debian 12 (Docker) and Ubuntu 24.04 (Podman 4.9). This machine reports ${ID} ${VERSION_ID}. Install Podman 4.4+ or Docker and run install.sh as a normal user."
            ;;
    esac
    # An already-installed Podman wins over the distro default when it is new
    # enough, and loses when it is older than Quadlet.
    if command -v podman >/dev/null 2>&1; then
        local ver=""
        if ver=$(podman_cli_version); then
            if version_ge "${ver}" 4.4; then
                ENGINE="podman"
                if version_ge "${ver}" 5.0; then
                    ENGINE_WHY="Podman ${ver}"
                else
                    ENGINE_WHY="Podman ${ver}; health-gated auto-update rollback needs Podman 5"
                fi
            else
                ENGINE="docker"
                ENGINE_WHY="Podman ${ver} is older than 4.4, which Quadlet needs"
            fi
        fi
    fi
}

choose_firewall() {
    # firewalld that is already running is left in place. ufw, if installed,
    # is used instead of a second packet filter. Otherwise nftables.
    FIREWALL="nftables"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        FIREWALL="firewalld"
    elif command -v ufw >/dev/null 2>&1; then
        FIREWALL="ufw"
    fi
}

detect_ssh_port() {
    local sshd_bin="" line=""
    if [[ -n "${CS_SSH_PORT:-}" ]]; then
        SSH_PORT="${CS_SSH_PORT}"
        return 0
    fi
    SSH_PORT=22
    sshd_bin=$(command -v sshd 2>/dev/null || true)
    if [[ -z "${sshd_bin}" && -x /usr/sbin/sshd ]]; then
        sshd_bin=/usr/sbin/sshd
    fi
    if [[ -n "${sshd_bin}" ]] && command -v awk >/dev/null 2>&1; then
        line=$("${sshd_bin}" -T 2>/dev/null | awk '$1 == "port" { print $2; exit }' || true)
        if [[ "${line}" =~ ^[0-9]+$ ]]; then
            SSH_PORT="${line}"
        fi
    fi
}

deploy_home() {
    local home=""
    # Tests point this at a scratch directory. A real run leaves it unset.
    if [[ -n "${CS_DEPLOY_HOME:-}" ]]; then
        printf '%s\n' "${CS_DEPLOY_HOME}"
        return 0
    fi
    if command -v getent >/dev/null 2>&1; then
        home=$(getent passwd "${DEPLOY_USER}" | cut -d: -f6 || true)
    fi
    if [[ -z "${home}" ]]; then
        home="/home/${DEPLOY_USER}"
    fi
    printf '%s\n' "${home}"
}

# ssh-keygen -l accepts a file of one or more public keys and rejects a bad line.
authorized_keys_ok() {
    local auth="$1"
    [[ -s "${auth}" ]] || return 1
    command -v ssh-keygen >/dev/null 2>&1 || return 1
    ssh-keygen -l -f "${auth}" >/dev/null 2>&1
}

# True when the deploy user can run sudo with no password and no tty.
deploy_has_nopasswd() {
    local bin=""
    command -v sudo >/dev/null 2>&1 || return 1
    bin=$(command -v runuser 2>/dev/null || true)
    if [[ -z "${bin}" && -x /usr/sbin/runuser ]]; then
        bin=/usr/sbin/runuser
    fi
    [[ -n "${bin}" ]] || return 1
    "${bin}" -u "${DEPLOY_USER}" -- sudo -n true >/dev/null 2>&1
}

fill_packages() {
    PACKAGES=(ca-certificates curl nftables fail2ban unattended-upgrades dbus-user-session sudo python3 rclone iproute2 auditd needrestart debsums apt-show-versions)
    if [[ "${ENGINE}" == "podman" ]]; then
        PACKAGES+=(podman uidmap)
    else
        PACKAGES+=(docker.io)
    fi
}

firewall_words() {
    local extra="" ports="${GAME_PORT}/udp"
    if [[ "${DOD}" == "1" ]]; then
        ports="${GAME_PORT}/udp, dod ${DOD_PORT}/udp"
    elif [[ "${GAME_PORT}" != "27016" ]]; then
        # 27016 stays open for the movement server. Day of Defeat already
        # names that port above.
        ports="${GAME_PORT}/udp, 27016/udp"
    fi
    if [[ "${TEST_SERVER}" == "1" ]]; then
        ports="${ports}, test ${TEST_PORT}/udp"
    fi
    if [[ "${FASTDL}" == "1" ]]; then
        extra=", fastdl ${FASTDL_PORT}/tcp"
    fi
    printf '%s, SSH %s/tcp, game %s%s, query-flood unit\n' \
        "${FIREWALL}" "${SSH_PORT}" "${ports}" "${extra}"
}

installer_path() {
    local dir parent
    dir="$(script_dir)"
    if [[ -n "${dir}" && -f "${dir}/../install.sh" ]]; then
        parent=$(cd "${dir}/.." && pwd) || return 1
        printf '%s\n' "${parent}/install.sh"
        return 0
    fi
    return 1
}

# A checkout already has install.sh. A piped bootstrap saves a copy that is
# still there after this process exits, instead of a temp file.
printed_installer() {
    local path=""
    if path=$(installer_path); then
        printf '%s\n' "${path}"
        return 0
    fi
    printf '%s\n' "${INSTALLER_STORE}"
}

save_installer() {
    local path="" tmp=""
    if path=$(installer_path); then
        printf '%s\n' "${path}"
        return 0
    fi
    install -d -m 755 /usr/local/lib/cs-server
    tmp=$(mktemp)
    ensure_curl
    curl -fsSL "${RAW_BASE}/install.sh" -o "${tmp}"
    install -m 644 "${tmp}" "${INSTALLER_STORE}"
    rm -f "${tmp}"
    printf '%s\n' "${INSTALLER_STORE}"
}

# INSTALL_ENV is the environment install.sh runs with.
build_install_env() {
    local uid="$1" home="$2" name
    INSTALL_ENV=(
        "HOME=${home}"
        "USER=${DEPLOY_USER}"
        "LOGNAME=${DEPLOY_USER}"
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        "XDG_RUNTIME_DIR=/run/user/${uid}"
        "CS_BACKUP=${CS_BACKUP}"
        "CS_RUNTIME=${ENGINE}"
    )
    for name in CS_SERVER_VERSION CS_SERVER_IMAGE CS_FASTDL CS_FASTDL_PORT CS_FASTDL_HOST \
        CS_PORT CS_MODE CS_BOTS CS_PROFILE SERVER_IP CS_RCON CS_AUTO_UPDATE CS_PIN_DIGEST \
        CS_METRICS_PORT CS_METRICS_BIND CS_GAME CS_INSTANCE CS_LAN_KIT FASTDL_URL \
        CS_BACKUP_KEEP CS_GSLT CS_INSECURE; do
        if [[ -n "${!name:-}" ]]; then
            INSTALL_ENV+=("${name}=${!name}")
        fi
    done
}

# The Day of Defeat install is a second run of install.sh: its own image,
# Quadlet unit (dod-server), config directory and state volume. It does not
# inherit Counter-Strike's mode, instance, LAN kit or FastDL sidecar.
build_dod_install_env() {
    local uid="$1" home="$2" name
    DOD_INSTALL_ENV=(
        "HOME=${home}"
        "USER=${DEPLOY_USER}"
        "LOGNAME=${DEPLOY_USER}"
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        "XDG_RUNTIME_DIR=/run/user/${uid}"
        "CS_BACKUP=${CS_BACKUP}"
        "CS_RUNTIME=${ENGINE}"
        "CS_GAME=dod"
        "CS_PORT=${DOD_PORT}"
        "CS_DOD_MODE=${CS_DOD_MODE:-pub}"
    )
    for name in CS_SERVER_VERSION CS_SERVER_IMAGE CS_PIN_DIGEST CS_RCON CS_AUTO_UPDATE CS_BACKUP_KEEP SERVER_IP; do
        if [[ -n "${!name:-}" ]]; then
            DOD_INSTALL_ENV+=("${name}=${!name}")
        fi
    done
    if [[ -n "${CS_DOD_GSLT:-}" ]]; then
        DOD_INSTALL_ENV+=("CS_GSLT=${CS_DOD_GSLT}")
    fi
    if [[ -n "${CS_DOD_PASSWORD:-}" ]]; then
        DOD_INSTALL_ENV+=("CS_DOD_PASSWORD=${CS_DOD_PASSWORD}")
    fi
}

# The test server is another Counter-Strike install.sh run: instance "test",
# its own port, the main image and a name that says what it is. It takes the
# deploy settings, not the stable server's version, mode or FastDL sidecar.
build_test_install_env() {
    local uid="$1" home="$2" name
    TEST_INSTALL_ENV=(
        "HOME=${home}"
        "USER=${DEPLOY_USER}"
        "LOGNAME=${DEPLOY_USER}"
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        "XDG_RUNTIME_DIR=/run/user/${uid}"
        "CS_BACKUP=${CS_BACKUP}"
        "CS_RUNTIME=${ENGINE}"
        "CS_INSTANCE=test"
        "CS_PORT=${TEST_PORT}"
        "CS_SERVER_IMAGE=${TEST_IMAGE}"
        "CS_HOSTNAME=${TEST_HOSTNAME}"
    )
    for name in CS_PIN_DIGEST CS_RCON CS_BACKUP_KEEP SERVER_IP; do
        if [[ -n "${!name:-}" ]]; then
            TEST_INSTALL_ENV+=("${name}=${!name}")
        fi
    done
    if [[ -n "${CS_TEST_GSLT:-}" ]]; then
        TEST_INSTALL_ENV+=("CS_GSLT=${CS_TEST_GSLT}")
    fi
}

print_install_command() {
    local installer="$1" item name
    printf 'runuser -u %q -- env' "${DEPLOY_USER}"
    for name in "${DOD_SCOPED_VARS[@]}"; do
        printf ' -u %q' "${name}"
    done
    for item in "${INSTALL_ENV[@]}"; do
        printf ' %q' "${item}"
    done
    printf ' bash %q\n' "${installer}"
}

print_plan() {
    local uid="UID" home="/home/${DEPLOY_USER}" installer=""
    info "Host: ${ID} ${VERSION_ID}"
    if command -v id >/dev/null 2>&1 && id "${DEPLOY_USER}" >/dev/null 2>&1; then
        info "Deploy user: ${DEPLOY_USER} (already exists)"
        uid=$(id -u "${DEPLOY_USER}")
        home=$(deploy_home)
    else
        info "Deploy user: ${DEPLOY_USER} (will create)"
    fi
    info "Engine: ${ENGINE} (${ENGINE_WHY})"
    info "Packages: ${PACKAGES[*]}"
    info "Downloads: install ca-certificates and curl before anything is fetched"
    info "SSH: authentication unchanged (run --harden-ssh after a key login works; root key login stays unless --nopasswd-sudo)"
    info "Hardening: unattended-upgrades (no automatic reboot), fail2ban sshd jail (1h bans, growing to 1w, nftables), sysctl 60-cs-server.conf and 61-cs-hardening.conf"
    info "Hardening pass 2: sysctl 62-cs-hardening-extra.conf (sysrq and log_martians stay commented), modprobe blacklist, needrestart list-only, reboot-flag apt hook, auditd, debsums, apt-show-versions, tighter permissions"
    info "Idle reboot: cs-reboot-if-idle.timer, 04:05 to 07:45 America/Los_Angeles every 20 min, only when a reboot is pending, no human is playing, and no SSH session is open"
    info "Journal: persistent, 200M, kept 1 month"
    info "OOM: sshd -900, game containers 500"
    info "Admin helper: /usr/local/bin/cs and the login banner"
    info "Firewall: $(firewall_words)"
    if [[ "${FIREWALL}" == "nftables" ]]; then
        info "Firewall reload: systemctl reload cs-server-input cs-server-firewall"
    else
        info "Firewall reload: systemctl reload cs-server-firewall"
    fi
    info "Linger: loginctl enable-linger ${DEPLOY_USER}"
    if [[ "${ENGINE}" == "podman" ]]; then
        info "Boot: systemctl add-wants multi-user.target network-online.target"
    fi
    if [[ "${CS_BACKUP}" == "1" ]]; then
        info "Backups: on, daily, keep ${CS_BACKUP_KEEP:-14}, ~${DEPLOY_USER}/cs-server-backups"
        info "Off-site backups: hook enabled only when ~${DEPLOY_USER}/.config/cs-server/offsite.env is mode 600"
        info "Restore test: monthly, 1st at 04:40 America/Los_Angeles"
    else
        info "Backups: off (CS_BACKUP=0)"
    fi
    if [[ "${CS_UPDATE}" == "1" && "${TEST_SERVER}" == "1" ]]; then
        info "Image rollout: cs-server-update.timer, stable server on releases, test server on main, 04:15 America/Los_Angeles every 20 min through 07:55"
    elif [[ "${CS_UPDATE}" == "1" ]]; then
        info "Image rollout: cs-server-update.timer tracks main (CHANNEL=release for tags), 04:15 America/Los_Angeles every 20 min through 07:55"
    else
        info "Image rollout: off (CS_UPDATE=0)"
    fi
    if [[ "${CS_UPDATE}" == "1" ]]; then
        info "Image prune: cs-image-prune.timer, Sundays 05:30 America/Los_Angeles, dangling images and unused registry images older than 14 days"
    else
        info "Image prune: off (CS_UPDATE=0)"
    fi
    if [[ "${REGEN_HOST_KEYS}" == "1" ]]; then
        warn "SSH host keys: this run generates new keys. Clients will see a changed fingerprint and must forget the old one (ssh-keygen -R <host>)."
    else
        info "SSH host keys: left as they are (pass --regenerate-host-keys once for a template image)"
    fi
    warn_template_host_keys
    if [[ "${NOPASSWD_SUDO}" == "1" ]]; then
        info "Sudo: NOPASSWD for ${DEPLOY_USER}"
    fi
    if [[ "${CS_RESTART}" == "1" ]]; then
        info "Daily restart: on, 05:00 America/Los_Angeles, every 20 min until 08:00, only with no human players"
    else
        info "Daily restart: off (CS_RESTART=0)"
    fi
    if [[ "${CS_SANDBOX}" == "1" ]]; then
        info "Sandbox: Quadlet drop-ins, egress filter for ${DEPLOY_USER}, audit exec alerts (ops/sandbox/apply-sandbox.sh)"
    else
        info "Sandbox: off (pass --sandbox or CS_SANDBOX=1)"
    fi
    if mem_is_small; then
        info "Swap: add a 1 GiB swap file (this host has little RAM and little swap)"
    fi
    installer=$(printed_installer)
    build_install_env "${uid}" "${home}"
    info "Install command:"
    print_install_command "${installer}"
    if [[ "${DOD}" == "1" ]]; then
        build_dod_install_env "${uid}" "${home}"
        info "Day of Defeat (${CS_DOD_MODE:-pub}) on ${DOD_PORT}/udp, unit dod-server, volume dod-server-state:"
        # print_install_command reads INSTALL_ENV.
        INSTALL_ENV=("${DOD_INSTALL_ENV[@]}")
        print_install_command "${installer}"
    fi
    if [[ "${TEST_SERVER}" == "1" ]]; then
        build_test_install_env "${uid}" "${home}"
        info "Test server on ${TEST_PORT}/udp from ${TEST_IMAGE}, unit cs-server-test, volume cs-server-state-test (rollout: test on main, stable on releases):"
        INSTALL_ENV=("${TEST_INSTALL_ENV[@]}")
        print_install_command "${installer}"
    fi
}

mem_is_small() {
    local mem_kb=0 swap_kb=0 key val
    [[ -r /proc/meminfo ]] || return 1
    while read -r key val _; do
        case "${key}" in
            MemTotal:) mem_kb="${val}" ;;
            SwapTotal:) swap_kb="${val}" ;;
        esac
    done < /proc/meminfo
    [[ "${mem_kb}" =~ ^[0-9]+$ ]] || return 1
    [[ "${swap_kb}" =~ ^[0-9]+$ ]] || swap_kb=0
    [[ "${mem_kb}" -lt 1800000 && "${swap_kb}" -lt 524288 ]]
}

require_root() {
    [[ "$(id -u)" -eq 0 ]] || error "Run as root: sudo bash ops/bootstrap-vps.sh"
    command -v systemctl >/dev/null 2>&1 || error "systemd is required. This script targets a VPS; --dry-run is the container check."
}

create_user() {
    if id "${DEPLOY_USER}" >/dev/null 2>&1; then
        ok "User ${DEPLOY_USER} already exists"
        return 0
    fi
    useradd --create-home --shell /bin/bash --comment "CS 1.6 server" "${DEPLOY_USER}"
    ok "Created user ${DEPLOY_USER}"
}

install_ssh_keys() {
    local home auth key
    [[ ${#SSH_KEYS[@]} -gt 0 ]] || return 0
    home=$(deploy_home)
    [[ -d "${home}" ]] || error "Home directory ${home} does not exist"
    auth="${home}/.ssh/authorized_keys"
    install -d -m 700 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${home}/.ssh"
    if [[ ! -f "${auth}" ]]; then
        touch "${auth}"
    fi
    chown "${DEPLOY_USER}:${DEPLOY_USER}" "${auth}"
    chmod 600 "${auth}"
    for key in "${SSH_KEYS[@]}"; do
        if grep -qxF -- "${key}" "${auth}"; then
            info "SSH key already present for ${DEPLOY_USER}"
        else
            printf '%s\n' "${key}" >> "${auth}"
            ok "Installed an SSH key for ${DEPLOY_USER}"
        fi
    done
}

sshd_bin() {
    local bin=""
    bin=$(command -v sshd 2>/dev/null || true)
    if [[ -z "${bin}" && -x /usr/sbin/sshd ]]; then
        bin=/usr/sbin/sshd
    fi
    printf '%s\n' "${bin}"
}

# Reload the running daemon. Never restart: a restart drops the session that
# is applying the change.
reload_sshd() {
    if systemctl cat ssh.service >/dev/null 2>&1; then
        systemctl reload ssh || return 1
        return 0
    fi
    if systemctl cat sshd.service >/dev/null 2>&1; then
        systemctl reload sshd || return 1
        return 0
    fi
    return 1
}

# sshd -T prints the first value it kept. prohibit-password is reported as
# without-password. A provider file that sorts later must not win.
sshd_effective_ok() {
    local bin="$1" root_login="$2" effective="" expect_root="without-password"
    effective=$("${bin}" -T 2>/dev/null) || return 1
    if [[ "${root_login}" == "no" ]]; then
        expect_root="no"
    fi
    grep -qi "^permitrootlogin ${expect_root}$" <<< "${effective}" || return 1
    grep -qi "^passwordauthentication no$" <<< "${effective}" || return 1
    grep -qi "^kbdinteractiveauthentication no$" <<< "${effective}" || return 1
    grep -qi "^x11forwarding no$" <<< "${effective}" || return 1
    grep -qi "^allowagentforwarding no$" <<< "${effective}" || return 1
    grep -qi "^maxauthtries 3$" <<< "${effective}" || return 1
    grep -qi "^logingracetime 30$" <<< "${effective}" || return 1
    grep -qi "^permitemptypasswords no$" <<< "${effective}" || return 1
    grep -qi "^pubkeyauthentication yes$" <<< "${effective}" || return 1
}

# Active directives only. A commented line is left alone. The same values go
# into the main file so a setting that sits above Include cannot beat the
# drop-in (sshd keeps the first value it reads).
rewrite_sshd_main() {
    local file="$1" root_login="$2" tmp=""
    [[ -f "${file}" ]] || return 0
    tmp=$(mktemp)
    awk -v root="${root_login}" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
        /^[[:space:]]*PermitRootLogin[[:space:]]+/ { print "PermitRootLogin " root; next }
        /^[[:space:]]*PasswordAuthentication[[:space:]]+/ { print "PasswordAuthentication no"; next }
        /^[[:space:]]*KbdInteractiveAuthentication[[:space:]]+/ { print "KbdInteractiveAuthentication no"; next }
        /^[[:space:]]*ChallengeResponseAuthentication[[:space:]]+/ { print "ChallengeResponseAuthentication no"; next }
        /^[[:space:]]*X11Forwarding[[:space:]]+/ { print "X11Forwarding no"; next }
        /^[[:space:]]*AllowAgentForwarding[[:space:]]+/ { print "AllowAgentForwarding no"; next }
        /^[[:space:]]*PermitEmptyPasswords[[:space:]]+/ { print "PermitEmptyPasswords no"; next }
        /^[[:space:]]*PubkeyAuthentication[[:space:]]+/ { print "PubkeyAuthentication yes"; next }
        /^[[:space:]]*MaxAuthTries[[:space:]]+/ { print "MaxAuthTries 3"; next }
        /^[[:space:]]*LoginGraceTime[[:space:]]+/ { print "LoginGraceTime 30"; next }
        { print }
    ' "${file}" > "${tmp}"
    cat "${tmp}" > "${file}"
    rm -f "${tmp}"
}

backup_ssh_dir() {
    local stamp="" dir=""
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dir="/root/cs-server-ssh-${stamp}"
    mkdir -p "${dir}/sshd_config.d"
    chmod 700 "${dir}"
    if [[ -f /etc/ssh/sshd_config ]]; then
        cp -a /etc/ssh/sshd_config "${dir}/sshd_config"
    fi
    if [[ -d /etc/ssh/sshd_config.d ]]; then
        cp -a /etc/ssh/sshd_config.d/. "${dir}/sshd_config.d/"
    fi
    printf '%s\n' "${dir}"
}

restore_ssh_backup() {
    local dir="$1"
    if [[ -f "${dir}/sshd_config" ]]; then
        cp -a "${dir}/sshd_config" /etc/ssh/sshd_config
    fi
    rm -rf /etc/ssh/sshd_config.d
    mkdir -p /etc/ssh/sshd_config.d
    chmod 755 /etc/ssh/sshd_config.d
    if [[ -d "${dir}/sshd_config.d" ]]; then
        cp -a "${dir}/sshd_config.d/." /etc/ssh/sshd_config.d/
    fi
}

install_nopasswd_sudo() {
    local file="/etc/sudoers.d/cs-server" tmp=""
    command -v visudo >/dev/null 2>&1 || error "visudo is required to install NOPASSWD sudo (package sudo)"
    tmp=$(mktemp)
    cat > "${tmp}" <<EOF
# Managed by ops/bootstrap-vps.sh --nopasswd-sudo.
# ${DEPLOY_USER} can administer this host without a password. That is what
# lets --harden-ssh turn root SSH login off. Without this flag, root key
# login stays the admin path.
${DEPLOY_USER} ALL=(ALL) NOPASSWD:ALL
Defaults:${DEPLOY_USER} !requiretty
EOF
    chmod 440 "${tmp}"
    if ! visudo -cf "${tmp}" >/dev/null; then
        rm -f "${tmp}"
        error "The NOPASSWD sudoers drop-in was rejected by visudo. Nothing was installed."
    fi
    install -m 440 -o root -g root "${tmp}" "${file}"
    rm -f "${tmp}"
    ok "NOPASSWD sudo installed for ${DEPLOY_USER} (${file})"
}

root_authorized_keys() {
    printf '%s\n' "${CS_ROOT_AUTHORIZED_KEYS:-/root/.ssh/authorized_keys}"
}

# The account that would be locked out. sudo from cs sets SUDO_USER=cs;
# a root shell has no SUDO_USER.
invoking_user() {
    if [[ -n "${SUDO_USER:-}" ]]; then
        printf '%s\n' "${SUDO_USER}"
        return 0
    fi
    printf '%s\n' root
}

validate_allow_users_syntax() {
    local list="$1"
    [[ "${list}" =~ ^[a-z_][a-z0-9_-]*( [a-z_][a-z0-9_-]*)*$ ]] ||
        error "--allow-users must be plain user names separated by single spaces"
}

user_key_file() {
    local u="$1" home=""
    if [[ "${u}" == "root" ]]; then
        root_authorized_keys
        return 0
    fi
    if [[ "${u}" == "${DEPLOY_USER}" ]]; then
        printf '%s\n' "$(deploy_home)/.ssh/authorized_keys"
        return 0
    fi
    if command -v getent >/dev/null 2>&1; then
        home=$(getent passwd "${u}" | cut -d: -f6 || true)
    fi
    if [[ -z "${home}" ]]; then
        home="/home/${u}"
    fi
    printf '%s\n' "${home}/.ssh/authorized_keys"
}

# AllowUsers can lock a session out. The list must name real accounts, must
# include whoever is running this, and must include someone who already has
# a key. A dry run skips the id(1) check when id is not on PATH (the
# container plan) and still rejects a list that omits the invoking user.
check_allow_users() {
    local u="" me="" found=0 keyed=0 keyfile=""
    local -a users=()
    [[ -n "${ALLOW_USERS}" ]] || return 0
    validate_allow_users_syntax "${ALLOW_USERS}"
    me=$(invoking_user)
    read -r -a users <<< "${ALLOW_USERS}"
    for u in "${users[@]}"; do
        if command -v id >/dev/null 2>&1; then
            id "${u}" >/dev/null 2>&1 || error "AllowUsers: no such user ${u}"
        elif [[ "${DRY_RUN}" != "1" ]]; then
            error "id is required to check AllowUsers"
        fi
        if [[ "${u}" == "${me}" ]]; then
            found=1
        fi
        keyfile=$(user_key_file "${u}")
        if [[ -s "${keyfile}" ]]; then
            keyed=1
        fi
    done
    if [[ "${found}" != "1" ]]; then
        error "AllowUsers must include the user running this (${me}), or you lock yourself out"
    fi
    if [[ "${keyed}" != "1" ]]; then
        error "No listed user has an authorized_keys file"
    fi
}

# Default only when both accounts can log in with a key. Otherwise leave
# AllowUsers unset: a one-sided list would lock the other account out.
resolve_allow_users() {
    local root_keys="" deploy_keys=""
    [[ "${ALLOW_USERS_EXPLICIT}" == "1" ]] && return 0
    root_keys=$(root_authorized_keys)
    deploy_keys="$(deploy_home)/.ssh/authorized_keys"
    if authorized_keys_ok "${root_keys}" && authorized_keys_ok "${deploy_keys}"; then
        if [[ "${DEPLOY_USER}" == "root" ]]; then
            ALLOW_USERS="root"
        else
            ALLOW_USERS="root ${DEPLOY_USER}"
        fi
    fi
}

render_ssh_pass2() {
    local src="" rendered=""
    src=$(ops_file ssh/01-cs-hardening.conf.in)
    if [[ -n "${ALLOW_USERS}" ]]; then
        rendered=$(sed "s|__ALLOW_USERS__|${ALLOW_USERS}|" "${src}")
        if [[ "${rendered}" == *"__ALLOW_USERS__"* ]]; then
            error "AllowUsers placeholder was not filled"
        fi
        printf '%s\n' "${rendered}"
        return 0
    fi
    grep -v '^AllowUsers ' "${src}"
}

ssh_listen_port() {
    local bin="$1" line=""
    line=$("${bin}" -T 2>/dev/null | awk '$1 == "port" { print $2; exit }' || true)
    printf '%s\n' "${line}"
}

# Pass-2 settings plus the port we observed before the edit. Login methods
# are checked separately by sshd_effective_ok (the 00- drop-in).
sshd_pass2_ok() {
    local bin="$1" prev_port="$2" effective="" macs="" got="" port=""
    effective=$("${bin}" -T 2>/dev/null) || return 1
    grep -qi '^loglevel verbose$' <<< "${effective}" || return 1
    grep -qi '^tcpkeepalive no$' <<< "${effective}" || return 1
    grep -qi '^permituserenvironment no$' <<< "${effective}" || return 1
    macs=$(awk '$1 == "macs" { print $2; exit }' <<< "${effective}")
    [[ -n "${macs}" ]] || return 1
    [[ "${macs}" != *hmac-sha1* ]] || return 1
    [[ "${macs}" == *hmac-sha2-512-etm@openssh.com* ]] || return 1
    if [[ -n "${prev_port}" ]]; then
        port=$(awk '$1 == "port" { print $2; exit }' <<< "${effective}")
        [[ "${port}" == "${prev_port}" ]] || return 1
    fi
    if [[ -n "${ALLOW_USERS}" ]]; then
        got=$(awk '$1 == "allowusers" { $1=""; sub(/^ /, ""); print; exit }' <<< "${effective}")
        [[ "${got,,}" == "${ALLOW_USERS,,}" ]] || return 1
    fi
}

# 0 when the on-disk sshd config already matches what --harden-ssh would write.
ssh_config_is_current() {
    local root_login="$1" src="$2" drop00="$3" drop01="$4"
    local expected00="" expected01="" main_new="" same=1
    expected00=$(mktemp)
    expected01=$(mktemp)
    awk -v root="${root_login}" '
        /^PermitRootLogin[[:space:]]/ { print "PermitRootLogin " root; next }
        { print }
    ' "${src}" > "${expected00}"
    render_ssh_pass2 > "${expected01}"
    if [[ ! -f "${drop00}" ]] || ! cmp -s "${expected00}" "${drop00}"; then
        same=0
    fi
    if [[ ! -f "${drop01}" ]] || ! cmp -s "${expected01}" "${drop01}"; then
        same=0
    elif [[ "$(stat -c %a "${drop01}" 2>/dev/null || stat -f %Lp "${drop01}")" != "600" ]]; then
        same=0
    fi
    if [[ "${same}" == "1" && -f /etc/ssh/sshd_config ]]; then
        main_new=$(mktemp)
        cp -a /etc/ssh/sshd_config "${main_new}"
        rewrite_sshd_main "${main_new}" "${root_login}"
        if ! cmp -s /etc/ssh/sshd_config "${main_new}"; then
            same=0
        fi
        rm -f "${main_new}"
    fi
    if [[ -f /etc/ssh/sshd_config.d/99-cs-server.conf ]] &&
        grep -q 'Managed by ops/bootstrap-vps.sh' /etc/ssh/sshd_config.d/99-cs-server.conf; then
        same=0
    fi
    if [[ -f /etc/ssh/sshd_config.d/01-hardening-pass2.conf ]]; then
        same=0
    fi
    rm -f "${expected00}" "${expected01}"
    [[ "${same}" == "1" ]]
}

abort_ssh_change() {
    local backup="$1" message="$2"
    if [[ "${SSH_REVERT_ARMED:-0}" == "1" ]]; then
        systemctl stop "${SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
        SSH_REVERT_ARMED=0
    fi
    restore_ssh_backup "${backup}"
    error "${message}"
}

start_ssh_revert_timer() {
    local backup="$1" script=""
    command -v systemd-run >/dev/null 2>&1 || return 1
    script=$(ops_file ssh-revert.sh)
    install -d -m 755 /usr/local/lib/cs-server
    install -m 755 "${script}" /usr/local/lib/cs-server/ssh-revert.sh
    systemctl stop "${SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemd-run --quiet --unit="${SSH_REVERT_UNIT}" --on-active="${SSH_REVERT_AFTER}" \
        --timer-property=AccuracySec=1s \
        /usr/local/lib/cs-server/ssh-revert.sh "${backup}" || return 1
    SSH_REVERT_ARMED=1
}

stop_ssh_revert_timer() {
    if systemctl stop "${SSH_REVERT_UNIT}.timer" >/dev/null 2>&1; then
        ok "sshd revert timer stopped"
        return 0
    fi
    info "no sshd revert timer running"
}

confirm_ssh() {
    local tmp="" dest="/etc/ssh/sshd_config.d/01-cs-hardening.conf"
    resolve_allow_users
    if [[ -n "${ALLOW_USERS}" ]]; then
        check_allow_users
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        info "SSH: would stop ${SSH_REVERT_UNIT}.timer if ${dest} matches"
        if [[ -n "${ALLOW_USERS}" ]]; then
            info "SSH: AllowUsers ${ALLOW_USERS}"
        else
            info "SSH: no AllowUsers line"
        fi
        info "Dry run: nothing was changed"
        return 0
    fi
    tmp=$(mktemp)
    render_ssh_pass2 > "${tmp}"
    if [[ ! -f "${dest}" ]] || ! cmp -s "${tmp}" "${dest}"; then
        rm -f "${tmp}"
        error "--confirm-ssh: ${dest} does not match this AllowUsers list. The revert timer was left running."
    fi
    rm -f "${tmp}"
    stop_ssh_revert_timer
}

# --harden-ssh only. The ordinary bootstrap never calls this.
# Password login is turned off only after a key is confirmed, and sshd is
# reloaded, not restarted. Root key login stays unless --nopasswd-sudo was
# passed and that sudo actually works. The 01- drop-in does not change
# login methods, the SSH port, or the firewall. A timer restores the
# previous sshd config unless --confirm-ssh stops it.
harden_ssh() {
    local home="" auth="" root_login="prohibit-password" src="" drop="" drop01="" bin="" backup="" prev_port="" root_keys=""
    if [[ "${NOPASSWD_SUDO}" == "1" ]]; then
        root_login="no"
    fi
    if [[ ${#SSH_KEYS[@]} -gt 0 && "${DRY_RUN}" != "1" ]]; then
        install_ssh_keys
    fi
    home=$(deploy_home)
    auth="${home}/.ssh/authorized_keys"
    root_keys=$(root_authorized_keys)
    if [[ "${root_login}" == "no" ]]; then
        if ! authorized_keys_ok "${auth}"; then
            error "${DEPLOY_USER} has no valid authorized key at ${auth}. --nopasswd-sudo turns root SSH off, so this key has to work first. Nothing was changed."
        fi
    elif ! authorized_keys_ok "${auth}" && ! authorized_keys_ok "${root_keys}"; then
        error "No valid authorized key for ${DEPLOY_USER} (${auth}) or for root. Password login was not changed."
    fi
    resolve_allow_users
    if [[ -n "${ALLOW_USERS}" ]]; then
        check_allow_users
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        if [[ "${root_login}" == "no" ]]; then
            info "SSH: would install NOPASSWD sudo for ${DEPLOY_USER} and write 00-cs-server.conf with PermitRootLogin no"
        else
            info "SSH: would write /etc/ssh/sshd_config.d/00-cs-server.conf (passwords off, root login by key only)"
        fi
        info "SSH: would write /etc/ssh/sshd_config.d/01-cs-hardening.conf (verbose log, SHA-1 MACs removed)"
        if [[ -n "${ALLOW_USERS}" ]]; then
            info "SSH: AllowUsers ${ALLOW_USERS}"
        else
            info "SSH: no AllowUsers line (pass --allow-users, or add a key for both root and ${DEPLOY_USER})"
        fi
        info "SSH: would run sshd -t and reload sshd, not restart it"
        info "SSH: a ${SSH_REVERT_AFTER} timer (${SSH_REVERT_UNIT}.timer) restores the previous sshd config unless --confirm-ssh is run from a new session"
        info "SSH: login methods change only in the 00- drop-in. The SSH port and the firewall stay as they are"
        info "Dry run: nothing was changed"
        exit 0
    fi
    bin=$(sshd_bin)
    [[ -n "${bin}" ]] || error "sshd is not installed; nothing was changed"
    if [[ "${NOPASSWD_SUDO}" == "1" ]]; then
        install_nopasswd_sudo
        if ! deploy_has_nopasswd; then
            error "NOPASSWD sudo for ${DEPLOY_USER} did not work. Root SSH login was left unchanged."
        fi
    fi
    src=$(ops_file ssh/00-cs-server.conf)
    drop=/etc/ssh/sshd_config.d/00-cs-server.conf
    drop01=/etc/ssh/sshd_config.d/01-cs-hardening.conf
    if ssh_config_is_current "${root_login}" "${src}" "${drop}" "${drop01}"; then
        info "sshd drop-ins already match; not reloading and not starting a revert timer"
        return 0
    fi
    backup=$(backup_ssh_dir)
    prev_port=$(ssh_listen_port "${bin}")
    SSH_REVERT_ARMED=0
    mkdir -p /etc/ssh/sshd_config.d
    chmod 755 /etc/ssh/sshd_config.d
    if [[ -f /etc/ssh/sshd_config ]]; then
        rewrite_sshd_main /etc/ssh/sshd_config "${root_login}"
    fi
    awk -v root="${root_login}" '
        /^PermitRootLogin[[:space:]]/ { print "PermitRootLogin " root; next }
        { print }
    ' "${src}" > "${drop}"
    chmod 644 "${drop}"
    render_ssh_pass2 > "${drop01}"
    chmod 600 "${drop01}"
    # 99-cs-server.conf sorts with provider files such as 99-ctrl.conf, and
    # sshd keeps the first value, so that older name never applied. Drop it
    # when it is the file this script used to write. 01-hardening-pass2.conf
    # is the same drop-in from the hand-run pass; the timer puts it back if
    # this session is not confirmed.
    if [[ -f /etc/ssh/sshd_config.d/99-cs-server.conf ]] &&
        grep -q 'Managed by ops/bootstrap-vps.sh' /etc/ssh/sshd_config.d/99-cs-server.conf; then
        rm -f /etc/ssh/sshd_config.d/99-cs-server.conf
    fi
    if [[ -f /etc/ssh/sshd_config.d/01-hardening-pass2.conf ]]; then
        rm -f /etc/ssh/sshd_config.d/01-hardening-pass2.conf
        info "SSH: removed 01-hardening-pass2.conf (replaced by 01-cs-hardening.conf)"
    fi
    if ! "${bin}" -t; then
        abort_ssh_change "${backup}" "sshd -t rejected the drop-in. The previous sshd config was restored and sshd was not reloaded."
    fi
    if ! sshd_effective_ok "${bin}" "${root_login}"; then
        abort_ssh_change "${backup}" "sshd -T does not show the hardened settings (a directive before Include wins, or sshd_config.d is not included). The previous config was restored and sshd was not reloaded."
    fi
    if ! sshd_pass2_ok "${bin}" "${prev_port}"; then
        abort_ssh_change "${backup}" "sshd -T does not show the pass-2 settings (log level, MACs, AllowUsers, or the SSH port). The previous config was restored and sshd was not reloaded."
    fi
    if ! start_ssh_revert_timer "${backup}"; then
        abort_ssh_change "${backup}" "Could not start the sshd revert timer. The previous config was restored and sshd was not reloaded."
    fi
    if ! reload_sshd; then
        abort_ssh_change "${backup}" "sshd reload failed. The previous config was restored and sshd was not restarted."
    fi
    if [[ "${root_login}" == "no" ]]; then
        ok "sshd: password login off, root login off (${DEPLOY_USER} has NOPASSWD sudo)"
    else
        ok "sshd: password login off, root login by key only"
    fi
    if [[ -n "${ALLOW_USERS}" ]]; then
        ok "sshd: AllowUsers ${ALLOW_USERS}"
    fi
    info "Rollback copy: ${backup}"
    if [[ -n "${ALLOW_USERS}" ]]; then
        info "Open a new SSH session, then run: sudo bash ops/bootstrap-vps.sh --confirm-ssh --allow-users \"${ALLOW_USERS}\""
    else
        info "Open a new SSH session, then run: sudo bash ops/bootstrap-vps.sh --confirm-ssh"
    fi
    info "If you do nothing, ${SSH_REVERT_UNIT}.timer restores the previous sshd config in ${SSH_REVERT_AFTER}."
}

restore_host_keys() {
    local dir="$1" f=""
    for f in /etc/ssh/ssh_host_*; do
        [[ -e "${f}" ]] || continue
        rm -f "${f}"
    done
    for f in "${dir}"/ssh_host_*; do
        [[ -e "${f}" ]] || continue
        mv "${f}" /etc/ssh/
    done
}

# Off unless --regenerate-host-keys is passed. A later bootstrap without the
# flag does not touch host keys. Passing the flag again rotates them again.
regenerate_host_keys() {
    local stamp="" dir="" bin="" f="" pub="" old_umask=""
    warn "Regenerating SSH host keys. Every client that has connected here will see a changed fingerprint and refuse to log in until the old key is removed (ssh-keygen -R <host>). This session stays up: sshd is reloaded, not restarted. Running this again changes the fingerprint again."
    if [[ "${DRY_RUN}" == "1" ]]; then
        info "SSH host keys: would back up /etc/ssh/ssh_host_* , drop any DSA key, generate new keys, and reload sshd"
        return 0
    fi
    command -v ssh-keygen >/dev/null 2>&1 || error "ssh-keygen is required to regenerate host keys"
    bin=$(sshd_bin)
    [[ -n "${bin}" ]] || error "sshd is not installed; host keys were not changed"
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dir="/root/cs-server-hostkeys-${stamp}"
    mkdir -p "${dir}"
    chmod 700 "${dir}"
    for f in /etc/ssh/ssh_host_*; do
        [[ -e "${f}" ]] || continue
        mv "${f}" "${dir}/"
    done
    old_umask=$(umask)
    umask 077
    if ! ssh-keygen -A; then
        umask "${old_umask}"
        restore_host_keys "${dir}"
        error "ssh-keygen -A failed. The previous host keys were restored and sshd was not reloaded."
    fi
    umask "${old_umask}"
    rm -f /etc/ssh/ssh_host_dsa_key /etc/ssh/ssh_host_dsa_key.pub
    if ! "${bin}" -t; then
        restore_host_keys "${dir}"
        error "sshd -t rejected the new host keys. The previous keys were restored and sshd was not reloaded."
    fi
    if ! reload_sshd; then
        restore_host_keys "${dir}"
        error "sshd reload failed after host key regeneration. The previous keys were restored and sshd was not restarted."
    fi
    ok "SSH host keys regenerated. Previous keys: ${dir}"
    warn "Clients must accept the new fingerprint before they can log in again."
    for pub in /etc/ssh/ssh_host_*.pub; do
        [[ -f "${pub}" ]] || continue
        ssh-keygen -lf "${pub}"
    done
}

# RackNerd's Debian 13 image ships apt and not curl. curl fetches install.sh
# and the firewall files over HTTPS, which needs a CA bundle. Idempotent: a
# second run with both already installed does not touch apt.
ensure_curl() {
    if command -v curl >/dev/null 2>&1 && dpkg -s ca-certificates >/dev/null 2>&1; then
        return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    info "Installing ca-certificates and curl"
    apt-get update
    apt-get install -y ca-certificates curl
    command -v curl >/dev/null 2>&1 || error "curl is not available after installing it"
    ok "curl and ca-certificates are installed"
}

install_packages() {
    export DEBIAN_FRONTEND=noninteractive
    # needrestart is in PACKAGES. List-only mode is installed first; these
    # variables cover the gap so apt does not restart a game unit.
    export NEEDRESTART_MODE=l
    export NEEDRESTART_SUSPEND=1
    apt-get update
    apt-get install -y "${PACKAGES[@]}"
    ok "Packages installed"
}

recheck_engine_version() {
    local ver=""
    [[ "${ENGINE}" == "podman" ]] || return 0
    ver=$(podman_cli_version) || error "Podman is installed but its version could not be read"
    if ! version_ge "${ver}" 4.4; then
        warn "Podman ${ver} is older than 4.4. Installing Docker instead."
        ENGINE="docker"
        ENGINE_WHY="Podman ${ver} is older than 4.4, which Quadlet needs"
        apt-get install -y docker.io
        systemctl enable --now docker.service
        return 0
    fi
    if ! version_ge "${ver}" 5.0; then
        warn "Podman ${ver}: Quadlet is available. Notify=healthy needs Podman 5, so an automatic update cannot roll back."
    else
        ok "Podman ${ver}"
    fi
}

configure_access() {
    if getent group sudo >/dev/null 2>&1; then
        usermod -aG sudo "${DEPLOY_USER}"
        ok "${DEPLOY_USER} is in the sudo group"
    else
        warn "No sudo group; ${DEPLOY_USER} was not granted sudo"
    fi
    if [[ "${ENGINE}" == "docker" ]]; then
        usermod -aG docker "${DEPLOY_USER}"
        systemctl enable --now docker.service
        ok "Docker is enabled and ${DEPLOY_USER} is in the docker group"
        return 0
    fi
    if ! grep -q "^${DEPLOY_USER}:" /etc/subuid 2>/dev/null; then
        usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "${DEPLOY_USER}"
        ok "Added subordinate uids for ${DEPLOY_USER}"
    fi
    if ! grep -q "^${DEPLOY_USER}:" /etc/subgid 2>/dev/null; then
        usermod --add-subgids 100000-165535 "${DEPLOY_USER}"
    fi
}

add_swap_if_small() {
    mem_is_small || return 0
    info "Adding a 1 GiB swap file so the image pull can finish on this host."
    if [[ ! -f /swapfile ]]; then
        if ! fallocate -l 1G /swapfile; then
            dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        fi
        chmod 600 /swapfile
        mkswap /swapfile
    fi
    if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
        swapon /swapfile
    fi
    if ! grep -q '^/swapfile[[:space:]]' /etc/fstab; then
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi
    ok "Swap file /swapfile is on"
}

relax_userns() {
    local sys="/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
    [[ "${ENGINE}" == "podman" ]] || return 0
    [[ -r "${sys}" ]] || return 0
    [[ "$(cat "${sys}")" == "1" ]] || return 0
    info "This kernel restricts unprivileged user namespaces. Relaxing that so rootless Podman can run."
    printf 'kernel.apparmor_restrict_unprivileged_userns=0\n' > /etc/sysctl.d/99-cs-server-userns.conf
    sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 >/dev/null
    ok "Unprivileged user namespaces are allowed"
}

configure_upgrades() {
    local src=""
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    # unattended-upgrades cannot see game players, so it must not reboot.
    # cs-reboot-if-idle does that when the host is idle.
    src=$(ops_file apt/52unattended-upgrades-local)
    install -Dm644 "${src}" /etc/apt/apt.conf.d/52unattended-upgrades-local
    if systemctl cat unattended-upgrades.service >/dev/null 2>&1; then
        systemctl enable --now unattended-upgrades.service
    fi
    ok "Unattended upgrades install packages and do not reboot on their own"
}

install_sysctl() {
    local src=""
    src=$(ops_file sysctl/60-cs-server.conf)
    install -Dm644 "${src}" /etc/sysctl.d/60-cs-server.conf
    src=$(ops_file sysctl/61-cs-hardening.conf)
    install -Dm644 "${src}" /etc/sysctl.d/61-cs-hardening.conf
    sysctl -p /etc/sysctl.d/60-cs-server.conf >/dev/null ||
        warn "Could not apply vm.swappiness now. /etc/sysctl.d/60-cs-server.conf is installed for the next boot."
    if sysctl -p /etc/sysctl.d/61-cs-hardening.conf >/dev/null; then
        ok "Sysctl hardening applied (/etc/sysctl.d/60-cs-server.conf and 61-cs-hardening.conf)"
    else
        warn "Could not apply every sysctl now. /etc/sysctl.d/61-cs-hardening.conf is installed for the next boot."
    fi
    src=$(ops_file sysctl/62-cs-hardening-extra.conf)
    if managed_install "${src}" /etc/sysctl.d/62-cs-hardening-extra.conf 644; then
        if sysctl -p /etc/sysctl.d/62-cs-hardening-extra.conf >/dev/null; then
            ok "Sysctl pass 2 applied (/etc/sysctl.d/62-cs-hardening-extra.conf)"
        else
            warn "Could not apply every pass-2 sysctl now. /etc/sysctl.d/62-cs-hardening-extra.conf is installed for the next boot."
        fi
    else
        ok "Sysctl pass 2 already installed (/etc/sysctl.d/62-cs-hardening-extra.conf)"
    fi
    retire_same_file /etc/sysctl.d/95-hardening-pass2.conf "${src}"
}

# 0 when dest was written, 1 when content and mode already matched.
managed_install() {
    local src="$1" dest="$2" mode="$3" cur=""
    [[ -f "${src}" ]] || error "Missing ${src}"
    if [[ -f "${dest}" ]] && cmp -s "${src}" "${dest}"; then
        cur=$(stat -c %a "${dest}" 2>/dev/null || stat -f %Lp "${dest}")
        if [[ "${cur}" == "${mode}" ]]; then
            return 1
        fi
    fi
    install -D -m "${mode}" "${src}" "${dest}"
    return 0
}

# Drop a hand-installed pass-2 file when it is byte-identical to the repo
# copy. A different file is left in place and named in a warning.
retire_same_file() {
    local old="$1" src="$2"
    [[ -f "${old}" ]] || return 0
    if cmp -s "${src}" "${old}"; then
        rm -f "${old}"
        ok "Removed duplicate ${old}"
        return 0
    fi
    warn "Left ${old} in place; it differs from the repo copy"
}

install_needrestart_files() {
    local src="" wrote=0
    src=$(ops_file needrestart/50-list-only.conf)
    if managed_install "${src}" /etc/needrestart/conf.d/50-list-only.conf 644; then
        wrote=1
    fi
    src=$(ops_file needrestart-reboot-flag)
    if managed_install "${src}" /usr/local/sbin/needrestart-reboot-flag 755; then
        wrote=1
    fi
    src=$(ops_file apt/99zz-reboot-flag)
    if managed_install "${src}" /etc/apt/apt.conf.d/99zz-reboot-flag 644; then
        wrote=1
    fi
    if [[ "${wrote}" == "1" ]]; then
        ok "needrestart stays list-only, and stale systemd libraries set reboot-required"
    else
        ok "needrestart hooks already installed"
    fi
}

install_modprobe() {
    local src="" dest="/etc/modprobe.d/cs-server.conf"
    src=$(ops_file modprobe/cs-server.conf)
    if managed_install "${src}" "${dest}" 644; then
        ok "Module blacklist installed (${dest})"
    else
        ok "Module blacklist already installed"
    fi
    retire_same_file /etc/modprobe.d/hardening-pass2.conf "${src}"
}

render_audit_rules() {
    local base="${1:-}" p="" dir="" rel="" home_dir="" root_ssh=""
    local nullglob_was=0
    printf '%s\n' "## Managed by ops/bootstrap-vps.sh. Rollback: delete, then augenrules --load"
    for p in /etc/passwd /etc/shadow /etc/group /etc/gshadow; do
        printf '%s\n' "-w ${p} -p wa -k identity"
    done
    for p in /etc/sudoers /etc/sudoers.d; do
        if [[ -e "${base}${p}" ]]; then
            printf '%s\n' "-w ${p} -p wa -k sudoers"
        fi
    done
    printf '%s\n' "-w /etc/ssh/sshd_config -p wa -k sshd"
    if [[ -e "${base}/etc/ssh/sshd_config.d" ]]; then
        printf '%s\n' "-w /etc/ssh/sshd_config.d -p wa -k sshd"
    fi
    if [[ -n "${base}" ]]; then
        root_ssh="${base}/root/.ssh"
        home_dir="${base}/home"
    else
        root_ssh="/root/.ssh"
        home_dir="/home"
    fi
    if [[ -d "${root_ssh}" ]]; then
        printf '%s\n' "-w /root/.ssh -p wa -k ssh_keys"
    fi
    if shopt -q nullglob; then
        nullglob_was=1
    fi
    shopt -s nullglob
    for dir in "${home_dir}/"*/.ssh; do
        [[ -d "${dir}" ]] || continue
        if [[ -n "${base}" ]]; then
            rel="${dir#"${base}"}"
        else
            rel="${dir}"
        fi
        printf '%s\n' "-w ${rel} -p wa -k ssh_keys"
    done
    if [[ "${nullglob_was}" != "1" ]]; then
        shopt -u nullglob
    fi
    for p in /etc/nftables.conf /etc/nftables.d; do
        if [[ -e "${base}${p}" ]]; then
            printf '%s\n' "-w ${p} -p wa -k firewall"
        fi
    done
    for p in /etc/crontab /etc/cron.d /etc/systemd/system /etc/sysctl.d /etc/modprobe.d; do
        if [[ -e "${base}${p}" ]]; then
            printf '%s\n' "-w ${p} -p wa -k config"
        fi
    done
    printf '%s\n' "-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules"
}

install_audit() {
    local tmp="" dest="/etc/audit/rules.d/50-cs-hardening.rules" conf="/etc/audit/auditd.conf" legacy="/etc/audit/rules.d/50-hardening-pass2.rules"
    if ! command -v augenrules >/dev/null 2>&1; then
        warn "auditd is not installed; rules were not loaded"
        return 0
    fi
    tmp=$(mktemp)
    render_audit_rules > "${tmp}"
    if [[ -f "${dest}" ]] && cmp -s "${tmp}" "${dest}"; then
        rm -f "${tmp}"
        ok "audit rules already installed"
    else
        install -D -m 640 "${tmp}" "${dest}"
        rm -f "${tmp}"
        if [[ -f "${conf}" ]]; then
            sed -i \
                -e 's/^max_log_file = .*/max_log_file = 8/' \
                -e 's/^num_logs = .*/num_logs = 5/' \
                "${conf}"
        fi
        systemctl enable --now auditd >/dev/null 2>&1 || warn "could not enable auditd"
        augenrules --load >/dev/null 2>&1 || warn "augenrules --load failed; check auditctl -l"
        ok "auditd rules installed (${dest})"
    fi
    if [[ -f "${legacy}" ]] && grep -q 'Managed by harden-extra.sh' "${legacy}"; then
        rm -f "${legacy}"
        augenrules --load >/dev/null 2>&1 || true
        ok "Removed duplicate audit rules ${legacy}"
    fi
}

fix_mode() {
    local mode="$1" path="$2" log="$3" cur=""
    [[ -e "${path}" ]] || return 0
    cur=$(stat -c %a "${path}" 2>/dev/null || stat -f %Lp "${path}")
    [[ "${cur}" == "${mode}" ]] && return 0
    if [[ -n "${log}" ]]; then
        printf '%s %s\n' "${cur}" "${path}" >> "${log}"
    fi
    chmod "${mode}" "${path}"
    info "chmod ${mode} ${path} (was ${cur})"
}

# base is empty on a real host. Tests pass a scratch directory and set
# CS_DEPLOY_HOME under it. CS_HARDEN_PRIVATE_FILES is an optional space-
# separated list of absolute paths to chmod 600.
install_perms() {
    local base="${1:-}" log="" home="" envf="" p=""
    local -a extras=()
    local nullglob_was=0
    if [[ -n "${base}" ]]; then
        log="${base}/perms-before.txt"
    else
        log="/root/cs-server-perms-$(date -u +%Y%m%dT%H%M%SZ).txt"
    fi
    fix_mode 600 "${base}/etc/crontab" "${log}"
    fix_mode 600 "${base}/etc/ssh/sshd_config" "${log}"
    fix_mode 750 "${base}/etc/sudoers.d" "${log}"
    fix_mode 700 "${base}/root" "${log}"
    fix_mode 700 "${base}/root/.ssh" "${log}"
    fix_mode 600 "${base}/root/.ssh/authorized_keys" "${log}"
    home=$(deploy_home)
    if [[ -d "${home}/.config/cs-server" ]]; then
        fix_mode 700 "${home}/.config/cs-server" "${log}"
        if shopt -q nullglob; then
            nullglob_was=1
        fi
        shopt -s nullglob
        for envf in "${home}/.config/cs-server/"*.env; do
            fix_mode 600 "${envf}" "${log}"
        done
        if [[ "${nullglob_was}" != "1" ]]; then
            shopt -u nullglob
        fi
    fi
    if [[ -n "${CS_HARDEN_PRIVATE_FILES:-}" ]]; then
        read -r -a extras <<< "${CS_HARDEN_PRIVATE_FILES}"
        for p in "${extras[@]}"; do
            if [[ "${p}" != /* ]]; then
                error "CS_HARDEN_PRIVATE_FILES entries must be absolute paths"
            fi
            if [[ -n "${base}" && "${p}" != "${base}/"* ]]; then
                error "CS_HARDEN_PRIVATE_FILES must stay under the test root"
            fi
            if [[ -e "${p}" && ! -f "${p}" ]]; then
                error "CS_HARDEN_PRIVATE_FILES is not a file: ${p}"
            fi
            fix_mode 600 "${p}" "${log}"
        done
    fi
    if [[ -f "${log}" ]]; then
        chmod 600 "${log}"
    fi
}

# Restart journald only when the drop-in content changes, so a second bootstrap
# does not bounce the journal.
install_journald() {
    local src="" dest="/etc/systemd/journald.conf.d/50-cs-server.conf"
    src=$(ops_file journald/50-cs-server.conf)
    if [[ -f "${dest}" ]] && cmp -s "${src}" "${dest}"; then
        ok "journald limits already installed"
        return 0
    fi
    install -Dm644 "${src}" "${dest}"
    systemctl restart systemd-journald
    ok "journald: persistent storage, 200M, kept for 1 month"
}

# OOMScoreAdjust=-900 so the kernel kills the game before sshd. daemon-reload
# does not change the running listener; write the live score when we can.
install_ssh_oom() {
    local src="" dest="/etc/systemd/system/ssh.service.d/oom.conf" pid=""
    src=$(ops_file ssh/oom.conf)
    install -d -m 755 /etc/systemd/system/ssh.service.d
    if [[ ! -f "${dest}" ]] || ! cmp -s "${src}" "${dest}"; then
        install -m 644 "${src}" "${dest}"
        systemctl daemon-reload
    fi
    if systemctl cat ssh.service >/dev/null 2>&1; then
        pid=$(systemctl show ssh -p MainPID --value 2>/dev/null || true)
        if [[ "${pid}" =~ ^[1-9][0-9]*$ && -w "/proc/${pid}/oom_score_adj" ]]; then
            printf '%s\n' -900 > "/proc/${pid}/oom_score_adj" ||
                warn "Could not set the running sshd oom score. New sshd processes pick up the drop-in."
        fi
    fi
    ok "sshd OOM score is -900 (the game container is 500)"
}

install_admin_kit() {
    local src="" motd=""
    src=$(ops_file cs)
    motd=$(ops_file update-motd.d/50-cs-server)
    install -d -m 755 /usr/local/bin /etc/update-motd.d /etc/cs-server
    install -m 755 "${src}" /usr/local/bin/cs
    install -m 755 "${motd}" /etc/update-motd.d/50-cs-server
    printf 'CS_DEPLOY_USER=%s\n' "${DEPLOY_USER}" > /etc/cs-server/admin.env
    chmod 644 /etc/cs-server/admin.env
    ok "Admin helper installed: cs status, cs logs, cs backup-now, cs restart-if-idle"
}

install_restore_test() {
    local home="" script="" unit="" timer=""
    home=$(deploy_home)
    if [[ "${CS_BACKUP}" != "1" ]]; then
        if [[ -f "${home}/.config/systemd/user/cs-restore-test.timer" ]]; then
            user_systemctl disable --now cs-restore-test.timer || true
            rm -f \
                "${home}/.config/systemd/user/cs-restore-test.service" \
                "${home}/.config/systemd/user/cs-restore-test.timer" \
                "${home}/.local/bin/cs-restore-test"
            user_systemctl daemon-reload || true
        fi
        info "Monthly restore test: off (CS_BACKUP=0)"
        return 0
    fi
    script=$(ops_file cs-restore-test)
    unit=$(ops_file systemd/cs-restore-test.service)
    timer=$(ops_file systemd/cs-restore-test.timer)
    install -d -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${home}/.local/bin" "${home}/.config/systemd/user"
    install -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${script}" "${home}/.local/bin/cs-restore-test"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${unit}" "${home}/.config/systemd/user/cs-restore-test.service"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${timer}" "${home}/.config/systemd/user/cs-restore-test.timer"
    user_systemctl daemon-reload
    user_systemctl enable --now cs-restore-test.timer
    ok "Monthly restore test installed (1st of the month, 04:40 America/Los_Angeles)"
}

install_tmpfiles() {
    local src=""
    src=$(ops_file tmpfiles/cs-server.conf)
    install -Dm644 "${src}" /etc/tmpfiles.d/cs-server.conf
    if command -v systemd-tmpfiles >/dev/null 2>&1; then
        systemd-tmpfiles --create /etc/tmpfiles.d/cs-server.conf >/dev/null || true
    fi
    ok "Maintenance lock file is declared (idle restart, idle reboot, image rollout, image prune)"
}

# The test server rolls on main. An existing update.units gets its line once;
# the stable line is the operator's and is not rewritten, so a host that
# already ran on main is told how to move it to releases.
install_test_units_line() {
    local units="$1" home="" unit="" port="" from_unit=""
    home=$(deploy_home)
    unit="${home}/.config/containers/systemd/cs-server-test.container"
    # --test-server adds the line before the unit exists (--no-install).
    # A later bootstrap that did not pass the flag still adds it when the
    # Quadlet is already on disk, so the test server is not left off the rollout.
    if [[ "${TEST_SERVER}" != "1" && ! -f "${unit}" ]]; then
        return 0
    fi
    if ! grep -Eq '^[[:space:]]*cs-server-test[[:space:]]' "${units}"; then
        port="${TEST_PORT}"
        if [[ -f "${unit}" ]]; then
            from_unit=$(sed -n 's/^PublishPort=\([0-9][0-9]*\):[0-9][0-9]*\/udp$/\1/p' "${unit}" | head -1)
            if [[ "${from_unit}" =~ ^[0-9]+$ ]]; then
                port="${from_unit}"
            fi
        fi
        printf 'cs-server-test %s channel=main\n' "${port}" >> "${units}"
        ok "Image rollout: cs-server-test follows main"
    fi
    if grep -Eq '^[[:space:]]*scoutzknivez[[:space:]]' "${units}" &&
        ! grep -Eq '^[[:space:]]*scoutzknivez[[:space:]].*channel=release' "${units}"; then
        warn "The stable server is not on channel=release in ${units}. Add channel=release to its scoutzknivez line so it only takes tagged releases."
    fi
}

# Seed update.env and update.units only when missing, so a later bootstrap
# does not reset CHANNEL or a movement line the operator added.
install_update() {
    local home="" script="" unit="" timer="" dest=""
    local prune_script="" prune_unit="" prune_timer="" removed=0
    home=$(deploy_home)
    if [[ "${CS_UPDATE}" != "1" ]]; then
        if [[ -f "${home}/.config/systemd/user/cs-server-update.timer" || -f "${home}/.local/bin/cs-server-update" ]]; then
            user_systemctl disable --now cs-server-update.timer || true
            rm -f \
                "${home}/.config/systemd/user/cs-server-update.service" \
                "${home}/.config/systemd/user/cs-server-update.timer" \
                "${home}/.local/bin/cs-server-update"
            removed=1
        fi
        if [[ -f "${home}/.config/systemd/user/cs-image-prune.timer" || -f "${home}/.local/bin/cs-image-prune" ]]; then
            user_systemctl disable --now cs-image-prune.timer || true
            rm -f \
                "${home}/.config/systemd/user/cs-image-prune.service" \
                "${home}/.config/systemd/user/cs-image-prune.timer" \
                "${home}/.local/bin/cs-image-prune"
            removed=1
        fi
        if [[ "${removed}" == "1" ]]; then
            user_systemctl daemon-reload || true
        fi
        info "Image rollout: off (CS_UPDATE=0)"
        info "Image prune: off (CS_UPDATE=0)"
        return 0
    fi
    script=$(ops_file cs-server-update)
    unit=$(ops_file systemd/cs-server-update.service)
    timer=$(ops_file systemd/cs-server-update.timer)
    install -d -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${home}/.local/bin" "${home}/.config/systemd/user" "${home}/.config/cs-server"
    install -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${script}" "${home}/.local/bin/cs-server-update"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${unit}" "${home}/.config/systemd/user/cs-server-update.service"
    dest="${home}/.config/systemd/user/cs-server-update.timer"
    if [[ -n "${CS_UPDATE_CALENDAR:-}" ]]; then
        # ENVIRON, not -v: awk -v would turn a backslash sequence into a
        # character.
        CAL="${CS_UPDATE_CALENDAR}" awk '
            /^OnCalendar=/ { print "OnCalendar=" ENVIRON["CAL"]; next }
            { print }
        ' "${timer}" > "${dest}"
        chown "${DEPLOY_USER}:${DEPLOY_USER}" "${dest}"
        chmod 644 "${dest}"
    else
        install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${timer}" "${dest}"
    fi
    if [[ ! -f "${home}/.config/cs-server/update.env" ]]; then
        cat > "${home}/.config/cs-server/update.env" <<EOF
CHANNEL=main
CS_UPDATE_REPO=KevinTCoughlin/cs-server
CS_UPDATE_IMAGE=ghcr.io/kevintcoughlin/cs-server
EOF
        chown "${DEPLOY_USER}:${DEPLOY_USER}" "${home}/.config/cs-server/update.env"
        chmod 644 "${home}/.config/cs-server/update.env"
    fi
    local stable_channel=""
    if [[ "${TEST_SERVER}" == "1" ]]; then
        stable_channel=" channel=release"
    fi
    if [[ ! -f "${home}/.config/cs-server/update.units" ]]; then
        cat > "${home}/.config/cs-server/update.units" <<EOF
# name port [image] [sidecar ...] [channel=main|release]
# The image defaults to CS_UPDATE_IMAGE, or to the repository already in the
# Quadlet Image= line when that is a registry image. Extra names share that
# image: they restart with the unit and roll back with it. A localhost image
# is left alone. channel= overrides CHANNEL (update.env) for one unit.
scoutzknivez ${GAME_PORT}${stable_channel}
# Movement image (climb and surf maps): ghcr.io/kevintcoughlin/cs-server-movement
# :main and :sha-<7>. Uncomment when those Quadlets are installed. The sidecar
# is not a game port; it is pinned and restarted with the game unit.
# cs-server-movement 27016 ghcr.io/kevintcoughlin/cs-server-movement cs-fastdl-movement
EOF
        chown "${DEPLOY_USER}:${DEPLOY_USER}" "${home}/.config/cs-server/update.units"
        chmod 644 "${home}/.config/cs-server/update.units"
    fi
    install_test_units_line "${home}/.config/cs-server/update.units"
    prune_script=$(ops_file cs-image-prune)
    prune_unit=$(ops_file systemd/cs-image-prune.service)
    prune_timer=$(ops_file systemd/cs-image-prune.timer)
    install -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${prune_script}" "${home}/.local/bin/cs-image-prune"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${prune_unit}" "${home}/.config/systemd/user/cs-image-prune.service"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${prune_timer}" "${home}/.config/systemd/user/cs-image-prune.timer"
    user_systemctl daemon-reload
    user_systemctl enable --now cs-server-update.timer
    user_systemctl enable --now cs-image-prune.timer
    ok "Image rollout installed (tracks main; CHANNEL=release in update.env for tags)"
    ok "Image prune installed (Sundays 05:30 America/Los_Angeles)"
}

# A RackNerd image ships host keys whose comment ends in nerdvm.com. Those
# keys are shared with every clone of the template. The flag that replaces
# them is off unless the operator passes it.
warn_template_host_keys() {
    local pub="/etc/ssh/ssh_host_ed25519_key.pub" line=""
    [[ "${REGEN_HOST_KEYS}" == "1" ]] && return 0
    command -v ssh-keygen >/dev/null 2>&1 || return 0
    [[ -f "${pub}" ]] || return 0
    line=$(ssh-keygen -lf "${pub}" 2>/dev/null || true)
    if [[ "${line}" == *nerdvm.com* ]]; then
        warn "SSH host key comment looks like a provider template. Pass --regenerate-host-keys once. Clients will see a new fingerprint."
    fi
}

# Ports the idle reboot asks about. An explicit CS_REBOOT_PORTS replaces the
# list. Otherwise the game ports this install knows are included, and so are
# 27015, 27016 and 27017: a second server on the usual extra port, including
# the test server, must block a reboot even when this bootstrap did not
# create it. A port nobody listens on is ignored by the script.
idle_reboot_ports() {
    local ports="" p=""
    if [[ -n "${CS_REBOOT_PORTS:-}" ]]; then
        printf '%s\n' "${CS_REBOOT_PORTS}"
        return 0
    fi
    ports="${GAME_PORT}"
    if [[ "${DOD}" == "1" && "${DOD_PORT}" != "${GAME_PORT}" ]]; then
        ports="${ports} ${DOD_PORT}"
    fi
    if [[ "${TEST_SERVER}" == "1" ]]; then
        ports="${ports} ${TEST_PORT}"
    fi
    for p in 27015 27016 27017; do
        case " ${ports} " in
            *" ${p} "*) ;;
            *) ports="${ports} ${p}" ;;
        esac
    done
    printf '%s\n' "${ports}"
}

install_idle_reboot() {
    local players="" reboot="" svc="" timer="" ports=""
    players=$(ops_file cs-players)
    reboot=$(ops_file cs-reboot-if-idle)
    svc=$(ops_file systemd/cs-reboot-if-idle.service)
    timer=$(ops_file systemd/cs-reboot-if-idle.timer)
    install -d -m 755 /usr/local/sbin /etc/cs-server
    install -m 755 "${players}" /usr/local/sbin/cs-players
    install -m 755 "${reboot}" /usr/local/sbin/cs-reboot-if-idle
    install -m 644 "${svc}" /etc/systemd/system/cs-reboot-if-idle.service
    install -m 644 "${timer}" /etc/systemd/system/cs-reboot-if-idle.timer
    ports=$(idle_reboot_ports)
    printf 'CS_REBOOT_PORTS="%s"\n' "${ports}" > /etc/cs-server/reboot.env
    chmod 644 /etc/cs-server/reboot.env
    systemctl daemon-reload
    systemctl enable --now cs-reboot-if-idle.timer
    ok "Idle reboot timer enabled (pending update, no human players, no SSH session)"
}

# The upload script is always installed with backups. The ExecStartPost hook
# is installed only when offsite.env exists and is mode 600, and removed when
# that file is gone, so a re-run turns the hook off again. The env file is
# never created here: it holds credentials and does not belong in git.
install_offsite() {
    local home="" script="" drop_src="" drop_dir="" drop="" env_file="" perm=""
    home=$(deploy_home)
    drop_dir="${home}/.config/systemd/user/cs-server-backup.service.d"
    drop="${drop_dir}/offsite.conf"
    if [[ "${CS_BACKUP}" != "1" ]]; then
        if [[ -f "${drop}" ]]; then
            rm -f "${drop}"
            user_systemctl daemon-reload || true
        fi
        info "Off-site backups: off (CS_BACKUP=0)"
        return 0
    fi
    script=$(ops_file cs-server-offsite)
    drop_src=$(ops_file systemd/offsite.conf)
    install -d -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${home}/.local/bin"
    install -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${script}" "${home}/.local/bin/cs-server-offsite"
    env_file="${home}/.config/cs-server/offsite.env"
    if [[ -f "${env_file}" ]]; then
        perm=$(stat -c %a "${env_file}" 2>/dev/null || stat -f %Lp "${env_file}")
        if [[ "${perm}" != "600" ]]; then
            if [[ -f "${drop}" ]]; then
                rm -f "${drop}"
                user_systemctl daemon-reload || true
            fi
            warn "Off-site backups: ${env_file} is mode ${perm}, not 600. The upload hook was not enabled."
            return 0
        fi
        install -d -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${drop_dir}"
        install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${drop_src}" "${drop}"
        user_systemctl daemon-reload
        ok "Off-site backups run after each daily backup"
        return 0
    fi
    if [[ -f "${drop}" ]]; then
        rm -f "${drop}"
        user_systemctl daemon-reload || true
        ok "Off-site backups: hook removed (${env_file} is not present)"
        return 0
    fi
    info "Off-site backups: disabled until ${env_file} exists (mode 600)"
}

# Two jail files, matching the live VPS.
# 50-bantime.conf is the shared ban length (the file that was added by hand).
# Rewriting that same path on a later run does not leave a second copy.
# cs-server.local is the sshd jail and the nftables action. It is .local, so
# fail2ban reads it after jail.d/*.conf and it wins over the distro action.
# It does not set bantime: 50-bantime.conf is the only place, and a jail-level
# bantime would hide that file. Other files in the directory
# (defaults-debian.conf, anything an admin added) are not removed.
# fail2ban is reloaded only when a file we own changed, so a second run does
# not disturb bans that are already in place.
install_fail2ban_jails() {
    local dir="$1" src="" rendered="" changed=0
    [[ -n "${dir}" && "${dir}" != "/" ]] || error "fail2ban jail directory is empty"
    valid_port SSH_PORT "${SSH_PORT}" 1
    src=$(ops_file fail2ban/50-bantime.conf)
    rendered=$(mktemp)
    awk -v port="${SSH_PORT}" '
        $0 == "port = __SSH_PORT__" { print "port = " port; next }
        { print }
    ' "$(ops_file fail2ban/cs-server.local)" > "${rendered}"
    if grep -q '__SSH_PORT__' "${rendered}"; then
        rm -f "${rendered}"
        error "fail2ban sshd jail still has the port placeholder"
    fi
    if [[ ! -f "${dir}/50-bantime.conf" ]] || ! cmp -s "${src}" "${dir}/50-bantime.conf"; then
        install -Dm644 "${src}" "${dir}/50-bantime.conf"
        changed=1
    fi
    if [[ ! -f "${dir}/cs-server.local" ]] || ! cmp -s "${rendered}" "${dir}/cs-server.local"; then
        install -Dm644 "${rendered}" "${dir}/cs-server.local"
        changed=1
    fi
    rm -f "${rendered}"
    if [[ "${changed}" == "1" ]]; then
        printf 'changed\n'
    else
        printf 'unchanged\n'
    fi
}

configure_fail2ban() {
    local changed=""
    changed=$(install_fail2ban_jails /etc/fail2ban/jail.d)
    systemctl enable --now fail2ban.service
    case "${changed}" in
        changed)
            systemctl reload fail2ban.service || systemctl restart fail2ban.service
            ;;
        unchanged) ;;
        *) error "fail2ban jail install returned '${changed}'" ;;
    esac
    ok "fail2ban sshd jail is on (bans grow from 1h to 1w)"
}

# Download a sibling under ops/ when this script was piped in. A checkout
# uses the file next to this one.
ops_file() {
    local rel="$1" dir local_path dest
    dir="$(script_dir)"
    local_path="${dir}/${rel}"
    if [[ -n "${dir}" && -f "${local_path}" ]]; then
        printf '%s\n' "${local_path}"
        return 0
    fi
    if [[ -z "${OPS_CACHE}" ]]; then
        OPS_CACHE=$(mktemp -d)
    fi
    dest="${OPS_CACHE}/${rel}"
    mkdir -p "${dest%/*}"
    if [[ ! -f "${dest}" ]]; then
        ensure_curl
        curl -fsSL "${RAW_BASE}/ops/${rel}" -o "${dest}"
    fi
    printf '%s\n' "${dest}"
}

# An nftables set of every game port this host should keep open. 27016 is
# the movement server. Bootstrap does not install that unit, and rewriting
# the define down to a single port would close it on the next run. Day of
# Defeat uses 27016 unless CS_DOD_PORT names another port, which is added too.
game_port_define() {
    local list="${GAME_PORT}"
    if [[ "${DOD}" == "1" && "${DOD_PORT}" != "${GAME_PORT}" ]]; then
        list="${list}, ${DOD_PORT}"
    fi
    if [[ "${TEST_SERVER}" == "1" ]]; then
        list="${list}, ${TEST_PORT}"
    fi
    if [[ ", ${list}," != *", 27016,"* ]]; then
        list="${list}, 27016"
    fi
    if [[ "${list}" == *,* ]]; then
        printf '{ %s }\n' "${list}"
    else
        printf '%s\n' "${list}"
    fi
}

# Quadlet drop-ins, the game-user egress table and exec alerts. Off unless
# --sandbox / CS_SANDBOX=1. The apply script restarts a unit only when its
# drop-in changed and two A2S samples both report no humans.
install_sandbox() {
    local script="" rel=""
    local -a rels=()
    [[ "${CS_SANDBOX}" == "1" ]] || return 0
    rels=(
        sandbox/apply-sandbox.sh
        sandbox/quadlet/50-sandbox-game.conf
        sandbox/quadlet/50-sandbox-fastdl.conf
        sandbox/firewall/cs-server-egress.nft
        sandbox/firewall/cs-server-egress.service
        sandbox/audit/55-cs-sandbox.rules
        sandbox/audit/cs-exec-check
        sandbox/systemd/cs-exec-check.service
        sandbox/systemd/cs-exec-check.timer
    )
    for rel in "${rels[@]}"; do
        ops_file "${rel}" >/dev/null
    done
    script=$(ops_file sandbox/apply-sandbox.sh)
    info "Sandbox: applying Quadlet drop-ins, egress filter and exec alerts"
    CS_USER="${DEPLOY_USER}" bash "${script}"
}

apply_firewall() {
    local src_fw src_unit src_in src_in_unit game_define
    game_define=$(game_port_define)
    src_fw=$(ops_file firewall/cs-server.nft)
    src_unit=$(ops_file firewall/cs-server-firewall.service)
    install -d -m 755 /etc/cs-server
    awk -v game="${game_define}" '
        /^define game_port/ { print "define game_port = " game; next }
        { print }
    ' "${src_fw}" > /etc/cs-server/firewall.nft
    chmod 644 /etc/cs-server/firewall.nft
    install -Dm644 "${src_unit}" /etc/systemd/system/cs-server-firewall.service

    if [[ "${FIREWALL}" == "nftables" ]]; then
        src_in=$(ops_file firewall/cs-server-input.nft)
        src_in_unit=$(ops_file firewall/cs-server-input.service)
        # CS_FASTDL=1 keeps the three per-source rules and sets the port.
        # Otherwise the block is removed so 27080 stays closed. A bare accept
        # is not written: new connections over 40/s (burst 80) drop, then a
        # source with more than 60 connections drops, then the rest is accepted.
        awk -v ssh="${SSH_PORT}" -v game="${game_define}" -v port="${FASTDL_PORT}" -v enable="${FASTDL}" '
            /^define ssh_port/ { print "define ssh_port = " ssh; next }
            /^define game_port/ { print "define game_port = " game; next }
            /^define fastdl_port/ {
                if (enable == "1") print "define fastdl_port = " port
                next
            }
            /^[[:space:]]*set fastdl_(new|ct) / { if (enable != "1") { skip = 1; next } }
            skip && /^[[:space:]]*}/ { skip = 0; next }
            skip { next }
            /^[[:space:]]*# FASTDL_RULE/ { if (enable != "1") next }
            /\$fastdl_port/ { if (enable != "1") next }
            { print }
        ' "${src_in}" > /etc/cs-server/input.nft
        chmod 644 /etc/cs-server/input.nft
        install -Dm644 "${src_in_unit}" /etc/systemd/system/cs-server-input.service
    elif [[ -f /etc/systemd/system/cs-server-input.service ]]; then
        systemctl disable --now cs-server-input.service
    fi

    systemctl daemon-reload
    # enable --now does not re-run a oneshot that is already active, so a
    # second run would keep the previous ports. Reload reads the file just
    # written. Restart covers a unit that is not in a state reload can apply.
    enable_and_reload cs-server-firewall.service
    ok "Query-flood nftables unit is enabled"

    if [[ "${FIREWALL}" == "nftables" ]]; then
        enable_and_reload cs-server-input.service
        if [[ "${TEST_SERVER}" == "1" ]]; then
            ok "nftables allows the test server's ${TEST_PORT}/udp"
        fi
        if [[ "${DOD}" == "1" ]]; then
            ok "nftables allows SSH ${SSH_PORT}/tcp and ${GAME_PORT}/udp and ${DOD_PORT}/udp"
        else
            ok "nftables allows SSH ${SSH_PORT}/tcp and ${GAME_PORT}/udp and 27016/udp"
        fi
        warn "Confirm a new SSH session before closing this one."
    elif [[ "${FIREWALL}" == "ufw" ]]; then
        ufw allow "${SSH_PORT}/tcp"
        ufw allow "${GAME_PORT}/udp"
        if [[ "${DOD}" == "1" ]]; then
            ufw allow "${DOD_PORT}/udp"
        elif [[ "${GAME_PORT}" != "27016" ]]; then
            ufw allow 27016/udp
        fi
        if [[ "${TEST_SERVER}" == "1" ]]; then
            ufw allow "${TEST_PORT}/udp"
        fi
        if [[ "${FASTDL}" == "1" ]]; then
            ufw allow "${FASTDL_PORT}/tcp"
        fi
        if ufw status | grep -q 'Status: active'; then
            ok "ufw is already active; the server ports are allowed"
        else
            info "Enabling ufw. SSH ${SSH_PORT}/tcp is allowed."
            ufw --force enable
            ok "ufw is enabled"
        fi
        warn "Confirm a new SSH session before closing this one."
    else
        firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"
        firewall-cmd --permanent --add-port="${GAME_PORT}/udp"
        if [[ "${DOD}" == "1" ]]; then
            firewall-cmd --permanent --add-port="${DOD_PORT}/udp"
        elif [[ "${GAME_PORT}" != "27016" ]]; then
            firewall-cmd --permanent --add-port=27016/udp
        fi
        if [[ "${TEST_SERVER}" == "1" ]]; then
            firewall-cmd --permanent --add-port="${TEST_PORT}/udp"
        fi
        if [[ "${FASTDL}" == "1" ]]; then
            firewall-cmd --permanent --add-port="${FASTDL_PORT}/tcp"
        fi
        firewall-cmd --reload
        ok "firewalld allows the server ports"
    fi
}

# enable --now leaves an already-active oneshot (RemainAfterExit) untouched.
enable_and_reload() {
    local unit="$1"
    systemctl enable --now "${unit}"
    systemctl reload "${unit}" || systemctl restart "${unit}"
}

enable_linger_user() {
    loginctl enable-linger "${DEPLOY_USER}"
    ok "Lingering enabled for ${DEPLOY_USER}"
}

# add-wants is itself idempotent: an existing wants symlink is left in place.
enable_network_online() {
    [[ "${ENGINE}" == "podman" ]] || return 0
    systemctl add-wants multi-user.target network-online.target
    ok "multi-user.target wants network-online.target"
}

start_user_manager() {
    local uid waited=0
    uid=$(id -u "${DEPLOY_USER}")
    systemctl start "user@${uid}.service"
    while [[ "${waited}" -lt 10 ]]; do
        [[ -d "/run/user/${uid}" ]] && break
        sleep 0.2
        waited=$((waited + 1))
    done
    [[ -d "/run/user/${uid}" ]] || error "The user manager for ${DEPLOY_USER} did not start"
    printf '%s\n' "${uid}"
}

user_systemctl() {
    local uid bin
    uid=$(id -u "${DEPLOY_USER}")
    [[ -d "/run/user/${uid}" ]] || error "The user manager for ${DEPLOY_USER} did not start"
    bin=$(command -v runuser 2>/dev/null || true)
    if [[ -z "${bin}" && -x /usr/sbin/runuser ]]; then
        bin=/usr/sbin/runuser
    fi
    [[ -n "${bin}" ]] || error "runuser is not installed (package util-linux)"
    "${bin}" -u "${DEPLOY_USER}" -- env "XDG_RUNTIME_DIR=/run/user/${uid}" systemctl --user "$@"
}

# Matches install.sh set_names for the Counter-Strike (or CS_GAME) install.
primary_service_name() {
    local game="${CS_GAME:-cstrike}" instance="${CS_INSTANCE:-}"
    if [[ "${game}" != "cstrike" ]]; then
        printf '%s-server%s\n' "${game}" "${instance:+-${instance}}"
    elif [[ -n "${instance}" ]]; then
        printf 'cs-server-%s\n' "${instance}"
    else
        printf '%s\n' scoutzknivez
    fi
}

detect_engine_name() {
    if [[ -n "${ENGINE}" ]]; then
        printf '%s\n' "${ENGINE}"
        return 0
    fi
    if command -v podman >/dev/null 2>&1; then
        printf '%s\n' podman
        return 0
    fi
    if command -v docker >/dev/null 2>&1; then
        printf '%s\n' docker
        return 0
    fi
    printf '%s\n' podman
}

write_restart_files() {
    local home="$1" runtime="$2" dest host="" name
    # install -d resets an existing directory to 755. server.cfg lives here
    # and install.sh keeps the directory mode 700, so match that.
    mkdir -p "${home}/.config/cs-server"
    chown "${DEPLOY_USER}:${DEPLOY_USER}" "${home}/.config/cs-server"
    chmod 700 "${home}/.config/cs-server"
    printf 'CS_RUNTIME=%s\n' "${runtime}" > "${home}/.config/cs-server/restart.env"
    chown "${DEPLOY_USER}:${DEPLOY_USER}" "${home}/.config/cs-server/restart.env"
    chmod 644 "${home}/.config/cs-server/restart.env"
    # Quadlet files override these ports. Docker has no Quadlet file, so this
    # list is how the timer finds those containers. --restart-only leaves an
    # existing list in place and discovers Quadlet units on disk.
    if [[ "${RESTART_ONLY}" == "1" ]]; then
        return 0
    fi
    if [[ "${SERVER_IP:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        host="${SERVER_IP}"
    fi
    dest="${home}/.config/cs-server/restart.targets"
    {
        name=$(primary_service_name)
        if [[ -n "${host}" ]]; then
            printf '%s %s %s\n' "${name}" "${GAME_PORT}" "${host}"
        else
            printf '%s %s\n' "${name}" "${GAME_PORT}"
        fi
        if [[ "${DOD}" == "1" ]]; then
            if [[ -n "${host}" ]]; then
                printf 'dod-server %s %s\n' "${DOD_PORT}" "${host}"
            else
                printf 'dod-server %s\n' "${DOD_PORT}"
            fi
        fi
        if [[ "${TEST_SERVER}" == "1" ]]; then
            if [[ -n "${host}" ]]; then
                printf 'cs-server-test %s %s\n' "${TEST_PORT}" "${host}"
            else
                printf 'cs-server-test %s\n' "${TEST_PORT}"
            fi
        fi
    } > "${dest}"
    chown "${DEPLOY_USER}:${DEPLOY_USER}" "${dest}"
    chmod 644 "${dest}"
}

remove_restart_units() {
    local home="$1"
    if [[ -f "${home}/.config/systemd/user/cs-server-restart.timer" ]]; then
        user_systemctl disable --now cs-server-restart.timer || true
    fi
    rm -f \
        "${home}/.config/systemd/user/cs-server-restart.service" \
        "${home}/.config/systemd/user/cs-server-restart.timer" \
        "${home}/.local/bin/cs-server-restart" \
        "${home}/.config/cs-server/restart.env" \
        "${home}/.config/cs-server/restart.targets"
    if [[ -d "/run/user/$(id -u "${DEPLOY_USER}")" ]]; then
        user_systemctl daemon-reload || true
    fi
}

# Copy the script and the user timer. A second run replaces the same files
# and enables the timer again. CS_RESTART=0 removes them.
install_daily_restart() {
    local home script unit timer runtime
    home=$(deploy_home)
    if [[ "${CS_RESTART}" != "1" ]]; then
        remove_restart_units "${home}"
        ok "Daily restart: off"
        return 0
    fi
    script=$(ops_file restart-idle.sh)
    unit=$(ops_file systemd/cs-server-restart.service)
    timer=$(ops_file systemd/cs-server-restart.timer)
    runtime=$(detect_engine_name)
    install -d -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${home}/.local/bin" "${home}/.config/systemd/user"
    install -m 755 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${script}" "${home}/.local/bin/cs-server-restart"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${unit}" "${home}/.config/systemd/user/cs-server-restart.service"
    install -m 644 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        "${timer}" "${home}/.config/systemd/user/cs-server-restart.timer"
    write_restart_files "${home}" "${runtime}"
    user_systemctl daemon-reload
    user_systemctl enable --now cs-server-restart.timer
    ok "Daily idle restart installed for ${DEPLOY_USER} (05:00 America/Los_Angeles, every 20 min until 08:00)"
}

run_installer() {
    local installer="" uid home runuser_bin="" name
    local -a unset_args=()
    home=$(deploy_home)
    uid=$(start_user_manager)
    # Persistent path: a piped --no-install must still be runnable after exit.
    installer=$(save_installer)
    install_daily_restart
    build_install_env "${uid}" "${home}"
    if [[ "${RUN_INSTALL}" == "0" ]]; then
        info "Host setup is done. Install command:"
        print_install_command "${installer}"
        if [[ "${DOD}" == "1" ]]; then
            build_dod_install_env "${uid}" "${home}"
            info "Day of Defeat install command:"
            INSTALL_ENV=("${DOD_INSTALL_ENV[@]}")
            print_install_command "${installer}"
        fi
        if [[ "${TEST_SERVER}" == "1" ]]; then
            build_test_install_env "${uid}" "${home}"
            info "Test server install command:"
            INSTALL_ENV=("${TEST_INSTALL_ENV[@]}")
            print_install_command "${installer}"
        fi
        install_offsite
        install_restore_test
        install_update
        return 0
    fi
    info "Running install.sh as ${DEPLOY_USER}"
    runuser_bin=$(command -v runuser 2>/dev/null || true)
    if [[ -z "${runuser_bin}" && -x /usr/sbin/runuser ]]; then
        runuser_bin=/usr/sbin/runuser
    fi
    [[ -n "${runuser_bin}" ]] || error "runuser is not installed (package util-linux)"
    for name in "${DOD_SCOPED_VARS[@]}"; do
        unset_args+=(-u "${name}")
    done
    "${runuser_bin}" -u "${DEPLOY_USER}" -- env "${unset_args[@]}" "${INSTALL_ENV[@]}" bash "${installer}"
    if [[ "${DOD}" == "1" ]]; then
        build_dod_install_env "${uid}" "${home}"
        info "Installing Day of Defeat on ${DOD_PORT}/udp"
        "${runuser_bin}" -u "${DEPLOY_USER}" -- env "${unset_args[@]}" "${DOD_INSTALL_ENV[@]}" bash "${installer}"
    fi
    if [[ "${TEST_SERVER}" == "1" ]]; then
        build_test_install_env "${uid}" "${home}"
        info "Installing the test server on ${TEST_PORT}/udp (${TEST_IMAGE})"
        "${runuser_bin}" -u "${DEPLOY_USER}" -- env "${unset_args[@]}" "${TEST_INSTALL_ENV[@]}" bash "${installer}"
    fi
    install_offsite
    install_restore_test
    install_update
}

# Test hooks. A normal run never sets CS_BOOTSTRAP_CALL. Paths must be
# absolute and must not point at the host's /etc, /root, /usr or /home, so a
# leaked variable cannot skip the rest of a real bootstrap or write over the
# live files.
refuse_host_tree() {
    local path="$1" label="$2"
    case "${path}" in
        / | /etc | /etc/* | /root | /root/* | /usr | /usr/* | /home | /home/*)
            error "${label} must not be a host path"
            ;;
        /*) ;;
        *) error "${label} must be an absolute path" ;;
    esac
    [[ -d "${path}" ]] || error "${label} is not a directory"
}

if [[ -n "${CS_BOOTSTRAP_CALL:-}" ]]; then
    case "${CS_BOOTSTRAP_CALL}" in
        install_fail2ban_jails)
            if [[ -z "${CS_FAIL2BAN_DIR:-}" ]]; then
                error "CS_BOOTSTRAP_CALL is only for tests (install_fail2ban_jails with CS_FAIL2BAN_DIR)"
            fi
            case "${CS_FAIL2BAN_DIR}" in
                /etc | /etc/*) error "CS_FAIL2BAN_DIR must not be under /etc" ;;
                /*) ;;
                *) error "CS_FAIL2BAN_DIR must be an absolute path" ;;
            esac
            if [[ -n "${CS_SSH_PORT:-}" ]]; then
                valid_port CS_SSH_PORT "${CS_SSH_PORT}" 1
                SSH_PORT="${CS_SSH_PORT}"
            fi
            install_fail2ban_jails "${CS_FAIL2BAN_DIR}"
            exit 0
            ;;
        check_allow_users)
            ALLOW_USERS="${CS_ALLOW_USERS:-}"
            ALLOW_USERS_EXPLICIT=1
            [[ -n "${CS_DEPLOY_USER:-}" ]] && DEPLOY_USER="${CS_DEPLOY_USER}"
            DRY_RUN="${CS_BOOTSTRAP_DRY_RUN:-0}"
            check_allow_users
            printf 'ok %s\n' "${ALLOW_USERS}"
            exit 0
            ;;
        resolve_allow_users)
            ALLOW_USERS=""
            ALLOW_USERS_EXPLICIT=0
            [[ -n "${CS_DEPLOY_USER:-}" ]] && DEPLOY_USER="${CS_DEPLOY_USER}"
            resolve_allow_users
            printf '%s\n' "${ALLOW_USERS}"
            exit 0
            ;;
        render_ssh_pass2)
            ALLOW_USERS="${CS_ALLOW_USERS:-}"
            render_ssh_pass2
            exit 0
            ;;
        install_perms)
            [[ -n "${CS_PERMS_ROOT:-}" ]] || error "install_perms tests require CS_PERMS_ROOT"
            refuse_host_tree "${CS_PERMS_ROOT}" "CS_PERMS_ROOT"
            [[ -n "${CS_DEPLOY_HOME:-}" ]] || error "install_perms tests require CS_DEPLOY_HOME"
            [[ "${CS_DEPLOY_HOME}" == "${CS_PERMS_ROOT}/"* ]] ||
                error "CS_DEPLOY_HOME must be under CS_PERMS_ROOT"
            [[ -n "${CS_DEPLOY_USER:-}" ]] && DEPLOY_USER="${CS_DEPLOY_USER}"
            install_perms "${CS_PERMS_ROOT}"
            exit 0
            ;;
        render_audit_rules)
            [[ -n "${CS_AUDIT_ROOT:-}" ]] || error "render_audit_rules tests require CS_AUDIT_ROOT"
            refuse_host_tree "${CS_AUDIT_ROOT}" "CS_AUDIT_ROOT"
            render_audit_rules "${CS_AUDIT_ROOT}"
            exit 0
            ;;
        install_test_units_line)
            [[ -n "${CS_DEPLOY_HOME:-}" ]] || error "install_test_units_line tests require CS_DEPLOY_HOME"
            refuse_host_tree "$(dirname "${CS_DEPLOY_HOME}")" "CS_DEPLOY_HOME parent"
            [[ -n "${CS_UPDATE_UNITS_FILE:-}" ]] || error "install_test_units_line tests require CS_UPDATE_UNITS_FILE"
            [[ "${CS_UPDATE_UNITS_FILE}" == "${CS_DEPLOY_HOME}/"* ]] ||
                error "CS_UPDATE_UNITS_FILE must be under CS_DEPLOY_HOME"
            install_test_units_line "${CS_UPDATE_UNITS_FILE}"
            exit 0
            ;;
        retire_same_file)
            [[ -n "${CS_RETIRE_ROOT:-}" ]] || error "retire_same_file tests require CS_RETIRE_ROOT"
            refuse_host_tree "${CS_RETIRE_ROOT}" "CS_RETIRE_ROOT"
            [[ -n "${CS_RETIRE_OLD:-}" && -n "${CS_RETIRE_SRC:-}" ]] ||
                error "retire_same_file tests require both paths"
            [[ "${CS_RETIRE_OLD}" == "${CS_RETIRE_ROOT}/"* ]] ||
                error "old path must be under CS_RETIRE_ROOT"
            [[ "${CS_RETIRE_SRC}" == "${CS_RETIRE_ROOT}/"* ]] ||
                error "src path must be under CS_RETIRE_ROOT"
            retire_same_file "${CS_RETIRE_OLD}" "${CS_RETIRE_SRC}"
            exit 0
            ;;
        *)
            error "CS_BOOTSTRAP_CALL is only for tests"
            ;;
    esac
fi

parse_args "$@"
validate
if [[ "${CONFIRM_SSH}" == "1" ]]; then
    if [[ "${DRY_RUN}" != "1" ]]; then
        require_root
    fi
    confirm_ssh
    exit 0
fi
if [[ "${RESTART_ONLY}" == "1" ]]; then
    if [[ "${DRY_RUN}" == "1" ]]; then
        if [[ "${CS_RESTART}" == "1" ]]; then
            info "Daily restart only: install the timer for ${DEPLOY_USER} (05:00 America/Los_Angeles, every 20 min until 08:00)"
        else
            info "Daily restart only: remove the timer for ${DEPLOY_USER}"
        fi
        info "Dry run: nothing was changed"
        exit 0
    fi
    require_root
    id "${DEPLOY_USER}" >/dev/null 2>&1 ||
        error "Deploy user ${DEPLOY_USER} does not exist. Run a full bootstrap before --restart-only."
    enable_linger_user
    start_user_manager >/dev/null
    install_daily_restart
    exit 0
fi
if [[ "${HARDEN_SSH}" == "1" ]]; then
    if [[ "${DRY_RUN}" != "1" ]]; then
        require_root
    fi
    if [[ "${REGEN_HOST_KEYS}" == "1" ]]; then
        regenerate_host_keys
    fi
    harden_ssh
    exit 0
fi
load_os
choose_engine
fill_packages
choose_firewall
detect_ssh_port
print_plan

if [[ "${DRY_RUN}" == "1" ]]; then
    info "Dry run: nothing was changed"
    exit 0
fi

require_root
if [[ "${REGEN_HOST_KEYS}" == "1" ]]; then
    regenerate_host_keys
fi
ensure_curl
create_user
install_ssh_keys
info "SSH authentication was not changed."
info "From a second terminal, confirm a key login: ssh ${DEPLOY_USER}@<this-host>"
info "Root key login is the admin path when ${DEPLOY_USER}'s password is locked."
info "After that login works: sudo bash ops/bootstrap-vps.sh --harden-ssh"
info "That turns password login off and leaves root key login on. Add --nopasswd-sudo only if ${DEPLOY_USER} should be the admin and root SSH should be turned off."
info "It reloads sshd and starts a ${SSH_REVERT_AFTER} revert timer. From a new session: sudo bash ops/bootstrap-vps.sh --confirm-ssh"
install_needrestart_files
install_packages
recheck_engine_version
configure_access
if [[ "${NOPASSWD_SUDO}" == "1" ]]; then
    install_nopasswd_sudo
fi
add_swap_if_small
relax_userns
configure_upgrades
install_sysctl
install_modprobe
install_audit
install_journald
install_ssh_oom
install_admin_kit
install_tmpfiles
install_idle_reboot
configure_fail2ban
apply_firewall
install_sandbox
enable_linger_user
enable_network_online
run_installer
install_perms
