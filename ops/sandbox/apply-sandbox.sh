#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
# Apply the cs-server sandbox pass on a VPS set up by ops/bootstrap-vps.sh.
#   sudo ./apply-sandbox.sh [--dry-run] [--no-restart] [--skip-egress] [--skip-audit]
# Quadlet drop-ins, egress nftables table for the game user, audit exec alerts.
#
# A second run that finds the same files does not restart units, does not
# reload nftables, and does not arm the 5-minute egress auto-revert. Units
# whose drop-in changed restart only after two A2S samples both report
# humans=0. A server with players is left running.
#
# Egress, when the rules change, is loaded under a 5-minute auto-revert.
# Confirm from a NEW ssh login with: sudo systemctl stop cs-egress-autorevert.timer
#
# Tests set CS_SANDBOX_ROOT to a throwaway prefix (not /, /etc, /root, /usr
# or /home). CS_USER, CS_UID, CS_HOME, CS_SUBUID, CS_HOST_IP, CS_RESOLVERS,
# CS_IMAGE_UID, CS_QUADLET_DIR, CS_PLAYERS, CS_NFT, CS_QUADLET_BIN,
# CS_GITHUB_META_FILE, CS_MAINTENANCE_LOCK and CS_IDLE_SAMPLE_GAP override
# detection.
set -euo pipefail

DRY=0
RESTART=1
EGRESS=1
AUDIT=1
for a in "$@"; do
    case "${a}" in
        --dry-run) DRY=1 ;;
        --no-restart) RESTART=0 ;;
        --skip-egress) EGRESS=0 ;;
        --skip-audit) AUDIT=0 ;;
        *) echo "unknown option ${a}" >&2; exit 2 ;;
    esac
done

HERE=$(cd "$(dirname "$0")" && pwd)
say() { printf '[sandbox] %s\n' "$*"; }

refuse_sandbox_root() {
    case "$1" in
        / | /etc | /etc/* | /root | /root/* | /usr | /usr/* | /home | /home/*)
            echo "CS_SANDBOX_ROOT must not be a host path" >&2
            exit 1
            ;;
        /*) ;;
        *)
            echo "CS_SANDBOX_ROOT must be an absolute path" >&2
            exit 1
            ;;
    esac
}

if [[ -n "${CS_SANDBOX_ROOT:-}" ]]; then
    CS_SANDBOX_ROOT=${CS_SANDBOX_ROOT%/}
    refuse_sandbox_root "${CS_SANDBOX_ROOT}"
fi

host_path() {
    if [[ -n "${CS_SANDBOX_ROOT:-}" ]]; then
        printf '%s%s\n' "${CS_SANDBOX_ROOT}" "$1"
    else
        printf '%s\n' "$1"
    fi
}

if [[ -z "${CS_SANDBOX_ROOT:-}" && "${EUID}" -ne 0 ]]; then
    echo "run as root" >&2
    exit 1
fi

CSU=${CS_USER:-cs}
if [[ -z "${CS_UID:-}" ]]; then
    CS_UID=$(id -u "${CSU}")
fi
if [[ -z "${CS_HOME:-}" ]]; then
    CS_HOME=$(getent passwd "${CSU}" | cut -d: -f6)
fi
if [[ -z "${CS_SUBUID:-}" ]]; then
    CS_SUBUID=$(awk -F: -v u="${CSU}" '$1==u{print $2; exit}' /etc/subuid)
fi
Q=${CS_QUADLET_DIR:-${CS_HOME}/.config/containers/systemd}
IMAGE_UID=${CS_IMAGE_UID:-10001}
if [[ ! "${CS_UID}" =~ ^[0-9]+$ || ! "${CS_SUBUID}" =~ ^[0-9]+$ || ! "${IMAGE_UID}" =~ ^[0-9]+$ ]]; then
    echo "could not detect uid/subuid" >&2
    exit 1
fi
CS_CONTAINER_UID=$((CS_SUBUID + IMAGE_UID - 1))

ipv4_re='^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
if [[ -z "${CS_HOST_IP:-}" ]]; then
    CS_HOST_IP=$(ip -4 route show default | awk '{
        for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }
    }')
fi
if [[ -z "${CS_RESOLVERS:-}" ]]; then
    CS_RESOLVERS=$(awk '/^nameserver [0-9.]+$/{printf "%s%s", s, $2; s=", "}' /etc/resolv.conf)
fi
[[ "${CS_HOST_IP}" =~ ${ipv4_re} ]] || { echo "could not detect host ip" >&2; exit 1; }
rest=${CS_RESOLVERS}
[[ -n "${rest}" ]] || { echo "could not detect resolvers" >&2; exit 1; }
while [[ -n "${rest}" ]]; do
    one=${rest%%, *}
    [[ "${one}" =~ ${ipv4_re} ]] || { echo "could not detect resolvers" >&2; exit 1; }
    if [[ "${rest}" == "${one}" ]]; then
        break
    fi
    rest=${rest#*, }
done

NFT=${CS_NFT:-/usr/sbin/nft}
QUADLET_BIN=${CS_QUADLET_BIN:-/usr/libexec/podman/quadlet}
PLAYERS=${CS_PLAYERS:-/usr/local/sbin/cs-players}
if [[ -n "${CS_SANDBOX_ROOT:-}" && -z "${CS_MAINTENANCE_LOCK:-}" ]]; then
    LOCK=$(host_path /run/lock/cs-server-maintenance.lock)
else
    LOCK=${CS_MAINTENANCE_LOCK:-/run/lock/cs-server-maintenance.lock}
fi

say "user=${CSU} uid=${CS_UID} container_uid=${CS_CONTAINER_UID} host_ip=${CS_HOST_IP} resolvers=${CS_RESOLVERS}"

TS=$(date -u +%Y%m%dT%H%M%SZ)
did_backup=0
backup_once() {
    local dest nft_out
    [[ "${did_backup}" == "1" ]] && return 0
    did_backup=1
    dest="$(host_path /root)/sandbox-backup-${TS}"
    if [[ "${DRY}" == "1" ]]; then
        say "would back up to ${dest}"
        return 0
    fi
    mkdir -p "${dest}"
    if [[ -d "${Q}" ]]; then
        cp -a "${Q}" "${dest}/quadlet"
    fi
    if [[ -x "${NFT}" ]]; then
        nft_out="${dest}/nft-ruleset.nft"
        "${NFT}" list ruleset > "${nft_out}" || true
    fi
    if [[ -d "$(host_path /etc/audit/rules.d)" ]]; then
        cp -a "$(host_path /etc/audit/rules.d)" "${dest}/audit-rules.d" || true
    fi
    say "backup: ${dest}"
}

as_user() {
    if [[ -n "${CS_SANDBOX_ROOT:-}" ]]; then
        "$@"
    else
        sudo -u "${CSU}" XDG_RUNTIME_DIR="/run/user/${CS_UID}" "$@"
    fi
}

idle_sample_gap() {
    local gap="${CS_IDLE_SAMPLE_GAP:-3}"
    if [[ ! "${gap}" =~ ^[0-9]+$ ]]; then
        gap=3
    fi
    printf '%s\n' "${gap}"
}

# 0 when two A2S samples both report humans=0. No port (FastDL) is idle.
unit_is_idle() {
    local port="$1" sample="" out="" humans="" gap=""
    [[ -n "${port}" ]] || return 0
    for sample in 1 2; do
        if ! out=$("${PLAYERS}" 127.0.0.1 "${port}" 2>/dev/null); then
            return 1
        fi
        humans=${out#humans=}
        humans=${humans%% *}
        [[ "${humans}" == "0" ]] || return 1
        if [[ "${sample}" == "1" ]]; then
            gap=$(idle_sample_gap)
            if [[ "${gap}" != "0" ]]; then
                sleep "${gap}"
            fi
        fi
    done
    return 0
}

game_port_of() {
    local file="$1" port=""
    port=$(sed -n 's/^PublishPort=\([0-9][0-9]*\):[0-9][0-9]*\/udp$/\1/p' "${file}" | head -1)
    if [[ -z "${port}" ]]; then
        port=$(sed -n 's/^Environment=PORT=\([0-9][0-9]*\)$/\1/p' "${file}" | head -1)
    fi
    printf '%s\n' "${port}"
}

install_mode() {
    local mode="$1" src="$2" dest="$3" own="${4:-}"
    mkdir -p "$(dirname "${dest}")"
    if [[ "${DRY}" == "1" ]]; then
        say "would install ${dest}"
        return 0
    fi
    if [[ -n "${own}" && -z "${CS_SANDBOX_ROOT:-}" ]]; then
        install -o "${CSU}" -g "${CSU}" -m "${mode}" "${src}" "${dest}"
    else
        install -m "${mode}" "${src}" "${dest}"
    fi
}

# --- 1) Quadlet drop-ins ----------------------------------------------------

dropin_changed=0
all_names=()
changed_names=()
shopt -s nullglob
containers=("${Q}"/*.container)
shopt -u nullglob
for f in ${containers[@]+"${containers[@]}"}; do
    n=$(basename "${f}" .container)
    all_names+=("${n}")
    if grep -q 'fastdl.sh' "${f}"; then
        src="${HERE}/quadlet/50-sandbox-fastdl.conf"
    else
        src="${HERE}/quadlet/50-sandbox-game.conf"
    fi
    dest="${Q}/${n}.container.d/50-sandbox.conf"
    if [[ -f "${dest}" ]] && cmp -s "${src}" "${dest}"; then
        say "unchanged ${n} drop-in"
        continue
    fi
    dropin_changed=1
    changed_names+=("${n}")
    if [[ "${DRY}" == "1" ]]; then
        backup_once
        say "would install ${dest}"
        continue
    fi
    backup_once
    dstdir="${Q}/${n}.container.d"
    if [[ -n "${CS_SANDBOX_ROOT:-}" ]]; then
        install -d -m 700 "${dstdir}"
    else
        install -d -o "${CSU}" -g "${CSU}" -m 700 "${dstdir}"
    fi
    install_mode 600 "${src}" "${dest}" own
done

if [[ "${dropin_changed}" == "1" && "${DRY}" != "1" ]]; then
    as_user "${QUADLET_BIN}" -dryrun -user >/dev/null
    as_user systemctl --user daemon-reload
fi

# --- 2) Egress --------------------------------------------------------------

github_git_v4() {
    local meta="" ranges=""
    if [[ -n "${CS_GITHUB_META_FILE:-}" ]]; then
        meta=$(cat "${CS_GITHUB_META_FILE}")
    else
        meta=$(curl -fsS --max-time 30 https://api.github.com/meta) || return 1
    fi
    ranges=$(printf '%s\n' "${meta}" | python3 -c '
import json, re, sys
data = json.load(sys.stdin)
ips = [x for x in data.get("git", []) if ":" not in x]
pat = re.compile(r"^[0-9.]+/[0-9]+$")
if not ips or any(pat.fullmatch(x) is None for x in ips):
    sys.exit(1)
print(", ".join(ips))
') || return 1
    printf '%s\n' "${ranges}"
}

apply_egress() {
    local gh="" tmp="" dest="" unit=""
    dest=$(host_path /etc/cs-server/egress.nft)
    unit=$(host_path /etc/systemd/system/cs-server-egress.service)
    if ! gh=$(github_git_v4); then
        if [[ -f "${dest}" ]]; then
            say "could not read GitHub ranges; leaving the installed egress rules"
            return 0
        fi
        echo "could not read GitHub git ranges" >&2
        return 1
    fi
    tmp=$(mktemp)
    sed -e "s|@CS_UID@|${CS_UID}|g" \
        -e "s|@HOST_IP@|${CS_HOST_IP}|g" \
        -e "s|@RESOLVERS@|${CS_RESOLVERS}|g" \
        -e "s|@GITHUB_GIT_V4@|${gh}|g" \
        "${HERE}/firewall/cs-server-egress.nft" > "${tmp}"
    "${NFT}" -c -f "${tmp}"
    if [[ -f "${dest}" ]] && cmp -s "${tmp}" "${dest}" \
        && [[ -f "${unit}" ]] && cmp -s "${HERE}/firewall/cs-server-egress.service" "${unit}"; then
        say "egress unchanged"
        rm -f "${tmp}"
        if [[ "${DRY}" == "1" ]]; then
            return 0
        fi
        if ! "${NFT}" list table inet cs_egress >/dev/null 2>&1; then
            say "egress table missing; loading the installed rules"
            "${NFT}" -f "${dest}"
        fi
        if ! systemctl is-enabled --quiet cs-server-egress.service; then
            systemctl enable cs-server-egress.service
        fi
        return 0
    fi
    if [[ "${DRY}" == "1" ]]; then
        backup_once
        say "would install ${dest} and load it under a 5-minute auto-revert"
        rm -f "${tmp}"
        return 0
    fi
    mkdir -p "$(dirname "${LOCK}")"
    touch "${LOCK}"
    exec 7>>"${LOCK}"
    if ! flock -n 7; then
        exec 7>&-
        rm -f "${tmp}"
        say "could not load egress (maintenance lock busy)"
        return 1
    fi
    backup_once
    install -d -m 755 "$(dirname "${dest}")" "$(dirname "${unit}")"
    install -m 644 "${tmp}" "${dest}"
    rm -f "${tmp}"
    install -m 644 "${HERE}/firewall/cs-server-egress.service" "${unit}"
    systemctl daemon-reload
    # Arm the revert before the load, so a ruleset that locks this session
    # out is removed even if the confirm command never runs. A second apply
    # of the same file does not reach this line.
    if ! systemd-run --unit=cs-egress-autorevert --on-active=300 "${NFT}" delete table inet cs_egress; then
        exec 7>&-
        return 1
    fi
    if ! "${NFT}" -f "${dest}"; then
        systemctl stop cs-egress-autorevert.timer >/dev/null 2>&1 || true
        exec 7>&-
        return 1
    fi
    exec 7>&-
    systemctl enable cs-server-egress.service
    say "egress loaded; auto-revert in 5 min. From a NEW ssh session: systemctl stop cs-egress-autorevert.timer"
}

if [[ "${EGRESS}" == "1" ]]; then
    apply_egress
fi

# --- 3) Audit exec alerts ---------------------------------------------------

apply_audit() {
    local tmp="" rules="" checker="" svc="" timer="" changed=0
    if ! command -v auditctl >/dev/null 2>&1; then
        say "auditd not installed; skipped audit step"
        return 0
    fi
    rules=$(host_path /etc/audit/rules.d/55-cs-sandbox.rules)
    checker=$(host_path /usr/local/sbin/cs-exec-check)
    svc=$(host_path /etc/systemd/system/cs-exec-check.service)
    timer=$(host_path /etc/systemd/system/cs-exec-check.timer)
    tmp=$(mktemp)
    sed "s/@CS_CONTAINER_UID@/${CS_CONTAINER_UID}/g" "${HERE}/audit/55-cs-sandbox.rules" > "${tmp}"
    if [[ ! -f "${rules}" ]] || ! cmp -s "${tmp}" "${rules}"; then
        changed=1
        if [[ "${DRY}" == "1" ]]; then
            say "would install ${rules}"
        else
            backup_once
            install -d -m 755 "$(dirname "${rules}")"
            install -m 640 "${tmp}" "${rules}"
        fi
    else
        say "unchanged audit rules"
    fi
    rm -f "${tmp}"
    if [[ ! -f "${checker}" ]] || ! cmp -s "${HERE}/audit/cs-exec-check" "${checker}"; then
        changed=1
        if [[ "${DRY}" == "1" ]]; then
            say "would install ${checker}"
        else
            backup_once
            install -d -m 755 "$(dirname "${checker}")"
            install -m 755 "${HERE}/audit/cs-exec-check" "${checker}"
        fi
    fi
    if [[ ! -f "${svc}" ]] || ! cmp -s "${HERE}/systemd/cs-exec-check.service" "${svc}"; then
        changed=1
        if [[ "${DRY}" == "1" ]]; then
            say "would install ${svc}"
        else
            backup_once
            install -d -m 755 "$(dirname "${svc}")"
            install -m 644 "${HERE}/systemd/cs-exec-check.service" "${svc}"
        fi
    fi
    if [[ ! -f "${timer}" ]] || ! cmp -s "${HERE}/systemd/cs-exec-check.timer" "${timer}"; then
        changed=1
        if [[ "${DRY}" == "1" ]]; then
            say "would install ${timer}"
        else
            backup_once
            install -m 644 "${HERE}/systemd/cs-exec-check.timer" "${timer}"
        fi
    fi
    if [[ "${DRY}" == "1" ]]; then
        return 0
    fi
    if [[ "${changed}" == "1" ]]; then
        augenrules --load
        systemctl daemon-reload
    fi
    if ! systemctl is-enabled --quiet cs-exec-check.timer; then
        systemctl enable --now cs-exec-check.timer
    fi
}

if [[ "${AUDIT}" == "1" ]]; then
    apply_audit
fi

# --- Restart units whose drop-in changed, and only when idle ----------------

if [[ "${dropin_changed}" != "1" ]]; then
    say "quadlet drop-ins unchanged; not restarting"
elif [[ "${RESTART}" != "1" ]]; then
    say "drop-ins updated; not restarting (--no-restart)"
else
    busy=0
    for n in ${all_names[@]+"${all_names[@]}"}; do
        port=$(game_port_of "${Q}/${n}.container")
        if ! unit_is_idle "${port}"; then
            say "SKIP restart ${n}: players online or player count unknown (restart later)"
            busy=1
        fi
    done
    if [[ "${busy}" == "1" ]]; then
        say "not restarting; a game port is not idle"
    elif [[ "${DRY}" == "1" ]]; then
        for n in ${changed_names[@]+"${changed_names[@]}"}; do
            say "would restart ${n}"
        done
    else
        mkdir -p "$(dirname "${LOCK}")"
        touch "${LOCK}"
        exec 8>>"${LOCK}"
        if ! flock -n 8; then
            say "another maintenance job holds ${LOCK}; not restarting"
        else
            for n in ${changed_names[@]+"${changed_names[@]}"}; do
                if as_user systemctl --user restart "${n}.service"; then
                    say "restarted ${n}"
                else
                    say "restart ${n} failed"
                fi
            done
            flock -u 8 || true
        fi
    fi
fi

say "done. Rollback: see ops/sandbox/README.md (Rollback)."
