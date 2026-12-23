#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# scripts/harden-elf.sh clears executable stacks on ELF binaries/shared libs
# and fails if any ELF still has PT_GNU_STACK RWE afterwards.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

BIN="${WORK}/bin"
HLDS="${WORK}/hlds"
STATE="${WORK}/state"
LOG="${WORK}/patchelf.log"
mkdir -p "${BIN}" "${HLDS}/cstrike/dlls" "${STATE}"

assert_contains "Containerfile runs harden-elf.sh" \
    "$(cat "${ROOT}/Containerfile")" "scripts/harden-elf.sh"

# Stub patchelf with per-file state stored in $STATE.
cat > "${BIN}/patchelf" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${PATCHELF_LOG}"
cmd="$1"
file="$2"
key=$(printf '%s' "${file}" | tr '/' '_')
case "${cmd}" in
    --print-execstack)
        cat "${PATCHELF_STATE}/${key}" 2>/dev/null || printf 'execstack: -\n'
        ;;
    --clear-execstack)
        if [ "${PATCHELF_FAIL_CLEAR:-0}" = "1" ]; then
            exit 0
        fi
        printf 'execstack: -\n' > "${PATCHELF_STATE}/${key}"
        ;;
    *)
        exit 2
        ;;
esac
EOF
chmod +x "${BIN}/patchelf"

REAL="${WORK}/real"
mkdir -p "${REAL}"
for cmd in bash find od tr cat mkdir rm; do
    ln -s "$(command -v "${cmd}")" "${REAL}/${cmd}"
done

write_elf() {
    printf '\177ELF\001\001\001\000' > "$1"
}

# 1) Non-ELF .so and text files are ignored; execstack: X ELF is cleared;
#    execstack: - and execstack: ? ELFs are left alone.
printf 'not-an-elf' > "${HLDS}/fake.so"
write_elf "${HLDS}/engine_i486.so"
write_elf "${HLDS}/cstrike/dlls/cs.so"
write_elf "${HLDS}/unknown.so"
chmod +x "${HLDS}/engine_i486.so"

k_engine=$(printf '%s' "${HLDS}/engine_i486.so" | tr '/' '_')
k_cs=$(printf '%s' "${HLDS}/cstrike/dlls/cs.so" | tr '/' '_')
k_unknown=$(printf '%s' "${HLDS}/unknown.so" | tr '/' '_')
printf 'execstack: X\n' > "${STATE}/${k_engine}"
printf 'execstack: -\n' > "${STATE}/${k_cs}"
printf 'execstack: ?\n' > "${STATE}/${k_unknown}"

: > "${LOG}"
out=$(PATCHELF_LOG="${LOG}" PATCHELF_STATE="${STATE}" PATH="${BIN}:${REAL}" \
    bash "${ROOT}/scripts/harden-elf.sh" "${HLDS}")
assert_contains "reports cleared count" "${out}" "verified 3 ELF file(s), cleared execstack on 1"
assert_contains "clears execstack on engine_i486.so" "$(cat "${LOG}")" "--clear-execstack ${HLDS}/engine_i486.so"
assert_not_contains "does not clear cs.so" "$(cat "${LOG}")" "--clear-execstack ${HLDS}/cstrike/dlls/cs.so"
assert_not_contains "does not clear unknown.so" "$(cat "${LOG}")" "--clear-execstack ${HLDS}/unknown.so"
assert_not_contains "ignores non-ELF fake.so" "$(cat "${LOG}")" "fake.so"

# 2) Fails if execstack: X remains after attempted clear.
printf 'execstack: X\n' > "${STATE}/${k_engine}"
if PATCHELF_FAIL_CLEAR=1 PATCHELF_LOG="${LOG}" PATCHELF_STATE="${STATE}" PATH="${BIN}:${REAL}" \
    bash "${ROOT}/scripts/harden-elf.sh" "${HLDS}" >/dev/null 2>&1; then
    fail "harden-elf.sh should fail when execstack remains"
fi

echo "harden_elf_test: ok"
