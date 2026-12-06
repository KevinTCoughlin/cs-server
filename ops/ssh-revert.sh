#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Restore an sshd backup taken by bootstrap-vps.sh --harden-ssh.
# systemd runs this once, CS_SSH_REVERT_AFTER after the reload (default
# 5min), unless --confirm-ssh stops cs-ssh-revert.timer. It reloads sshd.
# It does not restart sshd, and it does not change the firewall.
#
#   ssh-revert.sh /root/cs-server-ssh-<timestamp>
#   ssh-revert.sh <backup> <etc-dir>     tests pass a scratch directory
set -euo pipefail

backup="${1:?backup directory}"
etc="${2:-/etc/ssh}"

[[ "${etc}" == /* ]] || {
    printf 'sshd revert: refusing ssh dir %s\n' "${etc}" >&2
    exit 1
}
case "${etc}" in
    /etc/ssh | */etc/ssh) ;;
    *)
        printf 'sshd revert: refusing ssh dir %s\n' "${etc}" >&2
        exit 1
        ;;
esac
if [[ "${etc}" == "/etc/ssh" ]]; then
    case "${backup}" in
        /root/cs-server-ssh-*) ;;
        *)
            printf 'sshd revert: refusing backup %s\n' "${backup}" >&2
            exit 1
            ;;
    esac
fi
[[ -d "${backup}" ]] || {
    printf 'sshd revert: %s is not a directory\n' "${backup}" >&2
    exit 1
}
[[ -d "${etc}" ]] || {
    printf 'sshd revert: %s is not a directory\n' "${etc}" >&2
    exit 1
}

if [[ -f "${backup}/sshd_config" ]]; then
    cp -a "${backup}/sshd_config" "${etc}/sshd_config"
fi
rm -rf "${etc}/sshd_config.d"
mkdir -p "${etc}/sshd_config.d"
chmod 755 "${etc}/sshd_config.d"
if [[ -d "${backup}/sshd_config.d" ]]; then
    cp -a "${backup}/sshd_config.d/." "${etc}/sshd_config.d/"
fi

if ! sshd -t -f "${etc}/sshd_config"; then
    printf 'sshd revert: sshd -t failed; restored files were left in place and sshd was not reloaded\n' >&2
    exit 1
fi

if systemctl cat ssh.service >/dev/null 2>&1; then
    systemctl reload ssh
elif systemctl cat sshd.service >/dev/null 2>&1; then
    systemctl reload sshd
else
    printf 'sshd revert: no ssh service to reload\n' >&2
    exit 1
fi
logger -t cs-ssh-revert -- "restored ${backup}" || true
