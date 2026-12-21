#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Audit and harden legacy 32-bit/64-bit ELF binaries and shared libraries under
# a directory (default /hlds):
#   1. Clear executable-stack (PT_GNU_STACK RWE) on any ELF binary or .so so
#      dlopen() cannot mark the process stack executable or fail on newer glibc.
#   2. Fail if any ELF file still reports an executable stack after hardening.
#
#   scripts/harden-elf.sh [dir]
set -euo pipefail

ROOT="${1:-/hlds}"

die() { echo "[harden-elf] error: $*" >&2; exit 1; }
log() { echo "[harden-elf] $*"; }

[[ -d "${ROOT}" ]] || die "directory not found: ${ROOT}"
command -v patchelf >/dev/null 2>&1 || die "patchelf is required"

is_elf() {
    local magic
    magic=$(od -An -tx1 -N 4 "$1" 2>/dev/null) || return 1
    magic=${magic//[[:space:]]/}
    [[ "${magic}" == "7f454c46" ]]
}

checked=0
cleared=0

while IFS= read -r -d '' file; do
    is_elf "${file}" || continue
    checked=$((checked + 1))

    stack=$(patchelf --print-execstack "${file}" 2>/dev/null || true)
    if [[ "${stack}" == *"execstack"* && "${stack}" != "no-execstack" ]]; then
        # patchelf prints "execstack" when PT_GNU_STACK has X, "no-execstack" when NX.
        if [[ "${stack}" == "execstack" ]]; then
            patchelf --clear-execstack "${file}"
            cleared=$((cleared + 1))
            log "cleared execstack: ${file}"
        fi
    fi

    after=$(patchelf --print-execstack "${file}" 2>/dev/null || true)
    if [[ "${after}" == "execstack" ]]; then
        die "executable stack remains on ${file}"
    fi
done < <(find "${ROOT}" -type f \( -name '*.so' -o -name '*.so.*' -o -perm /111 \) -print0)

log "verified ${checked} ELF file(s), cleared execstack on ${cleared}"
