#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# The config bind mounts are listed by hand in five places. Every
# config/mapcycle*.txt, server.cfg and config/modes/ must appear in each, or
# edits to that file silently need an image rebuild on that deployment path.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "${ROOT}"

failed=0
# expect <file> <min count> <fixed string>
expect() {
    local file="$1" min="$2" needle="$3" count
    count=$(grep -cF -- "${needle}" "${file}" || true)
    if [[ "${count}" -lt "${min}" ]]; then
        printf '%s: expected %s occurrence(s) of %s, found %s\n' "${file}" "${min}" "${needle}" "${count}" >&2
        failed=1
    fi
}

names=(server.cfg)
for f in config/mapcycle*.txt; do
    names+=("${f##*/}")
done

for name in "${names[@]}"; do
    target=":/hlds/cstrike/${name}:ro"
    expect compose.yml 1 "${target}"
    expect quadlet/scoutzknivez.container 1 "${target}"
    expect justfile 1 "${target}"
done

# install.sh builds its mounts from CONFIG_FILES and CONFIG_DIRS (checked
# below), once for the Quadlet unit and once for `docker run`, so another
# game (CS_GAME) mounts into its own directory.
# shellcheck disable=SC2016 # the text is searched for as written
{
    expect install.sh 1 'Volume=${CONFIG_DIR}/${f}:/hlds/${GAME}/${f}:ro,Z'
    expect install.sh 1 '-v "${CONFIG_DIR}/${f}:/hlds/${GAME}/${f}:ro"'
    expect install.sh 1 'CONFIG_DIRS=(modes)'
}

# ops/cs-server and install.sh seed from one CONFIG_FILES array each.
for file in ops/cs-server install.sh; do
    line=$(grep -m1 '^CONFIG_FILES=(' "${file}") || line=""
    for name in "${names[@]}"; do
        if [[ " ${line#*(} " != *[\ \(]"${name}"[\ \)]* ]]; then
            printf '%s: CONFIG_FILES is missing %s\n' "${file}" "${name}" >&2
            failed=1
        fi
    done
done

modes=":/hlds/cstrike/modes:ro"
expect compose.yml 1 "${modes}"
expect quadlet/scoutzknivez.container 1 "${modes}"
expect justfile 1 "${modes}"
expect ops/cs-server 1 "${modes}"

# The state volume (bans, admins, stats, logs) is writable and mounted on
# every path; without it a replaced container starts from nothing.
state=":/hlds/state"
expect compose.yml 1 "${state}"
expect quadlet/scoutzknivez.container 1 "Volume=cs-server-state${state}"
expect justfile 1 "${state}"
expect ops/cs-server 1 "${state}"
expect install.sh 2 "${state}"
expect compose.yml 1 "name: \${CS_STATE_VOLUME:-cs-server-state}"
if grep -F -- "${state}:ro" compose.yml quadlet/scoutzknivez.container justfile ops/cs-server install.sh >&2; then
    printf 'the state volume must not be mounted read-only\n' >&2
    failed=1
fi

# Read-only root filesystem with a tmpfs for the console FIFO, on
# every path.
expect compose.yml 1 "read_only: true"
expect compose.yml 1 "- /tmp"
expect quadlet/scoutzknivez.container 1 "ReadOnly=true"
expect quadlet/scoutzknivez.container 1 "Tmpfs=/tmp"
expect install.sh 1 "ReadOnly=true"
expect install.sh 1 "--read-only"
expect install.sh 2 "/tmp"
expect justfile 1 "--read-only --tmpfs /tmp"
expect ops/cs-server 1 "--read-only --tmpfs /tmp"

# Docker and Podman run the server under their built-in seccomp profiles: no
# deployment path names a profile or turns seccomp off. The image still
# carries Docker's upstream default for installers from 1.1 to 1.4, which
# read it out of the image (ops/seccomp/README.md).
if grep -n 'seccomp[=:]' compose.yml compose.lan.yml compose.windows.yml quadlet/scoutzknivez.container justfile install.sh tests/e2e_test.sh tests/e2e_game_test.sh .github/workflows/*.yml >&2; then
    printf 'no deployment path or test may pass a seccomp option\n' >&2
    failed=1
fi
expect Containerfile 1 "ops/seccomp/docker-default.json /usr/local/share/cs-server/seccomp.json"
expect ops/seccomp/docker-default.json 1 '"defaultAction": "SCMP_ACT_ERRNO"'

# net.core.* sysctls belong to the host: a rootless container that asks for
# them does not start (crun: open /proc/sys/net/core/rmem_max: Permission denied).
if grep -n -i 'sysctl' compose.yml compose.windows.yml quadlet/scoutzknivez.container justfile ops/cs-server install.sh >&2; then
    printf 'no deployment path may set sysctls\n' >&2
    failed=1
fi

[[ "${failed}" -eq 0 ]] || exit 1
printf 'mount tests passed\n'
