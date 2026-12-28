#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# ops/backup-state.sh against a stubbed podman: it archives cs-server-state*,
# rotates old copies, and restores one archive onto the volume.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
STUBS="${WORK}/stubs"
VOLUME="${WORK}/volumes/cs-server-state/_data"
BACKUPS="${WORK}/backups"
mkdir -p "${STUBS}" "${VOLUME}"
printf 'banned\n' > "${VOLUME}/banned.cfg"

cat > "${STUBS}/podman" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${CALLS}"
cmd="$1"
shift
case "${cmd}" in
    volume)
        sub="$1"
        shift
        case "${sub}" in
            ls)
                printf '%s\n' "cs-server-state" "other-volume" "cs-server-state-lan1" \
                    "dod-server-state" "dod-server-two-state"
                ;;
            export)
                if [[ "${FAKE_EXPORT_FAIL:-0}" == "1" ]]; then
                    exit 1
                fi
                tar -C "${FAKE_VOLUME}" -cf - .
                ;;
            inspect)
                printf '%s\n' "${FAKE_VOLUME}"
                ;;
            create | rm)
                exit 0
                ;;
            import)
                tar -C "${FAKE_VOLUME}" -xf "$2"
                ;;
        esac
        ;;
    run)
        # A streamed extract that fails must not be treated as success.
        exit 1
        ;;
    unshare)
        "$@"
        ;;
    ps)
        if [[ "${FAKE_RUNNING:-0}" == "1" ]]; then
            printf '%s\n' abc
        fi
        ;;
    inspect)
        if [[ "${FAKE_RUNNING:-0}" == "1" ]]; then
            printf '%s\n' true
        else
            printf '%s\n' false
        fi
        ;;
esac
EOF
chmod +x "${STUBS}/podman"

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

run_backup() {
    set +e
    output=$(env PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" FAKE_VOLUME="${VOLUME}" \
        CS_BACKUP_DIR="${BACKUPS}" CS_RUNTIME=podman \
        bash "${ROOT}/ops/backup-state.sh" "$@" 2>&1)
    status=$?
    set -e
}

run_backup --help
expect_ok "--help"
assert_contains "--help mentions restore" "${output}" "--restore"

: > "${WORK}/calls"
run_backup
expect_ok "backup"
[[ -d "${BACKUPS}" ]] || fail "backup directory was not created"
assert_eq "backup directory is private" "700" "$(mode_of "${BACKUPS}")"
maps=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-[0-9]*T*Z.tar.gz' | wc -l | tr -d ' ')
assert_eq "default volume was archived" "1" "${maps}"
maps=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-lan1-*.tar.gz' | wc -l | tr -d ' ')
assert_eq "instance volume was archived" "1" "${maps}"
maps=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'dod-server-state-[0-9]*T*Z.tar.gz' | wc -l | tr -d ' ')
assert_eq "Day of Defeat volume was archived" "1" "${maps}"
maps=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'dod-server-two-state-*.tar.gz' | wc -l | tr -d ' ')
assert_eq "Day of Defeat instance volume was archived" "1" "${maps}"
if find "${BACKUPS}" -maxdepth 1 -type f -name 'other-volume-*' | grep -q .; then
    fail "an unrelated volume was archived"
fi
archive=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-[0-9]*T*Z.tar.gz' | head -n 1)
assert_eq "archive is private" "600" "$(mode_of "${archive}")"
gzip -t -- "${archive}" || fail "archive is not gzip"
listing=$(gzip -dc -- "${archive}" | tar -tf -)
assert_contains "archive contains banned.cfg" "${listing}" "banned.cfg"

# Older than the new archive, so rotation drops the earliest names.
rm -rf "${BACKUPS}"
mkdir -p "${BACKUPS}"
for i in 1 2 3 4 5; do
    printf 'old\n' | gzip -c > "${BACKUPS}/cs-server-state-2020010${i}T000000Z.tar.gz"
done
env PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" FAKE_VOLUME="${VOLUME}" \
    CS_BACKUP_DIR="${BACKUPS}" CS_RUNTIME=podman CS_BACKUP_KEEP=3 \
    bash "${ROOT}/ops/backup-state.sh" >/dev/null
kept=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-[0-9]*.tar.gz' ! -name 'cs-server-state-lan1-*' | wc -l | tr -d ' ')
assert_eq "rotation keeps 3 copies of the default volume" "3" "${kept}"
if [[ -f "${BACKUPS}/cs-server-state-20200101T000000Z.tar.gz" ]]; then
    fail "the oldest archive was kept"
fi

# A bad archive must not replace the live bytes. The stubbed engine refuses
# the extract; gzip rejects the file before that when it is not gzip at all.
printf 'changed\n' > "${VOLUME}/banned.cfg"
before=$(sha256sum "${VOLUME}/banned.cfg")
printf 'this is not gzip\n' > "${WORK}/cs-server-state-20200102T000000Z.tar.gz"
run_backup --restore "${WORK}/cs-server-state-20200102T000000Z.tar.gz"
expect_die "malformed archive" "not changed"
assert_eq "malformed archive leaves the volume" "changed" "$(cat "${VOLUME}/banned.cfg")"
# Valid gzip framing around a truncated tar payload.
printf 'banned\n' | gzip -c | head -c 12 > "${WORK}/cs-server-state-20200103T000000Z.tar.gz" || true
run_backup --restore "${WORK}/cs-server-state-20200103T000000Z.tar.gz"
expect_die "truncated archive" "not changed"
assert_eq "truncated archive leaves the volume" "changed" "$(cat "${VOLUME}/banned.cfg")"
after=$(sha256sum "${VOLUME}/banned.cfg")
assert_eq "failed restores keep the same checksum" "${before}" "${after}"
printf 'volume checksum before and after a bad restore: %s\n' "${before}"

run_backup --restore "${WORK}/no-such.tar.gz"
expect_die "missing archive" "Usage:"

output=$(env PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" FAKE_VOLUME="${VOLUME}" \
    FAKE_RUNNING=1 CS_BACKUP_DIR="${BACKUPS}" CS_RUNTIME=podman \
    bash "${ROOT}/ops/backup-state.sh" --restore "${WORK}/cs-server-state-20200102T000000Z.tar.gz" 2>&1) && status=0 || status=$?
if [[ "${status}" -eq 0 ]]; then
    fail "restore while the server is running should fail: ${output}"
fi
assert_contains "running server blocks restore" "${output}" "Stop the server"

env PATH="${STUBS}:${PATH}" CS_BACKUP_KEEP=0 CS_RUNTIME=podman \
    bash "${ROOT}/ops/backup-state.sh" >/dev/null 2>&1 && status=0 || status=$?
if [[ "${status}" -eq 0 ]]; then
    fail "CS_BACKUP_KEEP=0 should fail"
fi

# Leading zeros in CS_BACKUP_KEEP must be parsed in base 10, not octal
# (08 would crash bash arithmetic; 010 would keep 8 copies instead of 10).
rm -rf "${BACKUPS}"
mkdir -p "${BACKUPS}"
for i in $(seq -w 1 11); do
    printf 'old\n' | gzip -c > "${BACKUPS}/cs-server-state-202001${i}T000000Z.tar.gz"
done
env PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" FAKE_VOLUME="${VOLUME}" \
    CS_BACKUP_DIR="${BACKUPS}" CS_RUNTIME=podman CS_BACKUP_KEEP=010 \
    bash "${ROOT}/ops/backup-state.sh" >/dev/null
kept=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-[0-9]*.tar.gz' ! -name 'cs-server-state-lan1-*' | wc -l | tr -d ' ')
assert_eq "CS_BACKUP_KEEP=010 keeps 10 copies (base 10, not octal 8)" "10" "${kept}"
env PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" FAKE_VOLUME="${VOLUME}" \
    CS_BACKUP_DIR="${BACKUPS}" CS_RUNTIME=podman CS_BACKUP_KEEP=08 \
    bash "${ROOT}/ops/backup-state.sh" >/dev/null
kept=$(find "${BACKUPS}" -maxdepth 1 -type f -name 'cs-server-state-[0-9]*.tar.gz' ! -name 'cs-server-state-lan1-*' | wc -l | tr -d ' ')
assert_eq "CS_BACKUP_KEEP=08 keeps 8 copies without octal error" "8" "${kept}"

# Path-traversal and empty config restore targets must be refused.
CFG_ROOT="${WORK}/cfg-root"
mkdir -p "${CFG_ROOT}/cs-server"
printf 'SECRET=1\n' > "${CFG_ROOT}/cs-server/offsite.env"
printf 'hostname "old"\n' > "${CFG_ROOT}/cs-server/server.cfg"
mkdir -p "${WORK}/bad-cfg/other"
printf 'x\n' > "${WORK}/bad-cfg/other/server.cfg"
tar -C "${WORK}/bad-cfg" -czf "${WORK}/config-..-20200102T000000Z.tar.gz" other
cp "${WORK}/config-..-20200102T000000Z.tar.gz" "${WORK}/config-.-20200102T000000Z.tar.gz"
cp "${WORK}/config-..-20200102T000000Z.tar.gz" "${WORK}/config--20200102T000000Z.tar.gz"
cp "${WORK}/config-..-20200102T000000Z.tar.gz" "${WORK}/config-cs-server-20200102T000000Z.tar.gz"

for bad_arch in \
    "${WORK}/config-..-20200102T000000Z.tar.gz" \
    "${WORK}/config-.-20200102T000000Z.tar.gz" \
    "${WORK}/config--20200102T000000Z.tar.gz"; do
    set +e
    output=$(env PATH="${STUBS}:${PATH}" CS_CONFIG_ROOT="${CFG_ROOT}" CS_RUNTIME=podman \
        bash "${ROOT}/ops/backup-state.sh" --restore "${bad_arch}" 2>&1)
    status=$?
    set -e
    expect_die "refuse traversal config archive ${bad_arch##*/}" "Refusing volume name"
done

# Config archive missing the expected top-level directory must fail cleanly
# without leaking temp files or offsite.env copies in TMPDIR.
CFG_TMP="${WORK}/cfg-tmp"
mkdir -p "${CFG_TMP}"
set +e
output=$(env PATH="${STUBS}:${PATH}" TMPDIR="${CFG_TMP}" CS_CONFIG_ROOT="${CFG_ROOT}" CS_RUNTIME=podman \
    bash "${ROOT}/ops/backup-state.sh" --restore "${WORK}/config-cs-server-20200102T000000Z.tar.gz" 2>&1)
status=$?
set -e
expect_die "config archive missing top-level dir" "does not contain cs-server/"
leftovers=$(find "${CFG_TMP}" -mindepth 1 | wc -l | tr -d ' ')
assert_eq "failed config restore leaves no temp files or offsite.env copies" "0" "${leftovers}"
assert_eq "failed config restore keeps offsite.env intact" "SECRET=1" "$(cat "${CFG_ROOT}/cs-server/offsite.env")"

# Failed volume export must remove its temp file and .partial archive.
FAIL_BACKUPS="${WORK}/fail-backups"
FAIL_TMP="${WORK}/fail-tmp"
mkdir -p "${FAIL_BACKUPS}" "${FAIL_TMP}"
set +e
output=$(env PATH="${STUBS}:${PATH}" TMPDIR="${FAIL_TMP}" CALLS="${WORK}/calls" \
    FAKE_VOLUME="${VOLUME}" FAKE_EXPORT_FAIL=1 \
    CS_BACKUP_DIR="${FAIL_BACKUPS}" CS_STATE_VOLUME="cs-server-state" CS_RUNTIME=podman \
    bash "${ROOT}/ops/backup-state.sh" 2>&1)
status=$?
set -e
expect_die "failed volume export exits non-zero" "Could not archive"
leftovers=$(find "${FAIL_BACKUPS}" "${FAIL_TMP}" -mindepth 1 | wc -l | tr -d ' ')
assert_eq "failed volume export leaves no partial or temp files" "0" "${leftovers}"

# Docker hosts the game, and Podman is also on PATH. CS_RUNTIME must win.
BOTH="${WORK}/both"
mkdir -p "${BOTH}" "${WORK}/both-vol/volumes/cs-server-state/_data"
cat > "${BOTH}/podman" <<'EOF'
#!/bin/bash
printf 'podman %s\n' "$*" >> "${CALLS}"
if [[ "$1" == volume && "$2" == ls ]]; then
    printf 'cs-server-state\n'
fi
EOF
cat > "${BOTH}/docker" <<'EOF'
#!/bin/bash
printf 'docker %s\n' "$*" >> "${CALLS}"
if [[ "$1" == volume && "$2" == ls ]]; then
    printf 'cs-server-state\n'
fi
if [[ "$1" == volume && "$2" == export ]]; then
    tar -C "${FAKE_VOLUME}" -cf - .
fi
EOF
chmod +x "${BOTH}/podman" "${BOTH}/docker"
: > "${WORK}/both-calls"
env PATH="${BOTH}:${PATH}" CALLS="${WORK}/both-calls" FAKE_VOLUME="${WORK}/both-vol/volumes/cs-server-state/_data" \
    CS_BACKUP_DIR="${WORK}/both-backups" CS_RUNTIME=docker CS_SERVER_IMAGE=busybox \
    bash "${ROOT}/ops/backup-state.sh" >/dev/null
both_log=$(cat "${WORK}/both-calls")
assert_contains "docker is used when both engines exist" "${both_log}" "docker volume ls"
assert_not_contains "podman is not used when CS_RUNTIME=docker" "${both_log}" "podman "

# commit_staging rollback: if copying from /staging fails after writing an
# extra file and partially copying a directory, rollback must discard the
# partial copy and restore every original file without leaving .cs-restore-old.
RB_WORK="${WORK}/rollback-test"
RB_STUBS="${RB_WORK}/stubs"
RB_BIN="${RB_WORK}/bin"
RB_LIVE="${RB_WORK}/live"
RB_STAGE="${RB_WORK}/stage"
mkdir -p "${RB_STUBS}" "${RB_BIN}" "${RB_LIVE}/amxmodx" "${RB_STAGE}/amxmodx"
printf 'orig-ban\n' > "${RB_LIVE}/banned.cfg"
printf 'orig-admin\n' > "${RB_LIVE}/amxmodx/users.ini"
printf 'new-extra\n' > "${RB_STAGE}/aaa-extra.cfg"
printf 'new-admin\n' > "${RB_STAGE}/amxmodx/users.ini"
printf 'valid\n' | gzip -c > "${RB_WORK}/cs-server-state-20200105T000000Z.tar.gz"

RB_REAL_CP=$(command -v cp)
RB_REAL_MV=$(command -v mv)
cat > "${RB_BIN}/cp" <<'EOF'
#!/bin/bash
if [[ "${RB_FAIL_MODE:-}" == "copy" ]]; then
    for arg in "$@"; do
        if [[ "${arg}" == "amxmodx" ]]; then
            mkdir -p "${RB_LIVE_DIR}/amxmodx"
            printf 'partial\n' > "${RB_LIVE_DIR}/amxmodx/partial.ini"
            exit 1
        fi
    done
fi
exec "${RB_REAL_CP}" "$@"
EOF
cat > "${RB_BIN}/mv" <<'EOF'
#!/bin/bash
if [[ "${RB_FAIL_MODE:-}" == "move" ]]; then
    for arg in "$@"; do
        if [[ "${arg}" == "banned.cfg" && "${@: -1}" == *".cs-restore-old/" ]]; then
            exit 1
        fi
    done
fi
exec "${RB_REAL_MV}" "$@"
EOF
chmod +x "${RB_BIN}/cp" "${RB_BIN}/mv"

cat > "${RB_STUBS}/podman" <<'EOF'
#!/bin/bash
cmd="$1"
shift
case "${cmd}" in
    volume)
        case "$1" in
            inspect) printf '%s\n' "${RB_LIVE_DIR}" ;;
            create | rm) exit 0 ;;
        esac
        ;;
    run)
        is_sh=0
        c_script=""
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --entrypoint)
                    [[ "${2:-}" == "/bin/sh" ]] && is_sh=1
                    shift 2
                    ;;
                -c)
                    c_script="${2:-}"
                    shift 2
                    ;;
                *) shift ;;
            esac
        done
        if [[ "${is_sh}" -eq 1 ]]; then
            rewritten="${c_script//\/live/${RB_LIVE_DIR}}"
            rewritten="${rewritten//\/staging/${RB_STAGE_DIR}}"
            PATH="${RB_BIN_DIR}:${PATH}" RB_LIVE_DIR="${RB_LIVE_DIR}" RB_FAIL_MODE="${RB_FAIL_MODE}" \
                RB_REAL_CP="${RB_REAL_CP}" RB_REAL_MV="${RB_REAL_MV}" sh -c "${rewritten}"
            exit $?
        fi
        # Extract phase succeeds without touching RB_STAGE_DIR (already populated).
        cat >/dev/null
        exit 0
        ;;
    ps) ;;
    inspect) printf 'false\n' ;;
esac
EOF
chmod +x "${RB_STUBS}/podman"

# Phase 2 failure: copy fails after creating aaa-extra.cfg and partial amxmodx/.
set +e
output=$(env PATH="${RB_STUBS}:${PATH}" RB_BIN_DIR="${RB_BIN}" \
    RB_REAL_CP="${RB_REAL_CP}" RB_REAL_MV="${RB_REAL_MV}" \
    RB_LIVE_DIR="${RB_LIVE}" RB_STAGE_DIR="${RB_STAGE}" RB_FAIL_MODE="copy" \
    CS_RUNTIME=podman CS_SERVER_IMAGE=busybox \
    bash "${ROOT}/ops/backup-state.sh" --restore "${RB_WORK}/cs-server-state-20200105T000000Z.tar.gz" 2>&1)
status=$?
set -e
expect_die "commit_staging copy failure exits non-zero" "Could not swap in"
assert_eq "rollback restores banned.cfg" "orig-ban" "$(cat "${RB_LIVE}/banned.cfg" 2>/dev/null || echo MISSING)"
assert_eq "rollback restores amxmodx/users.ini" "orig-admin" "$(cat "${RB_LIVE}/amxmodx/users.ini" 2>/dev/null || echo MISSING)"
[[ ! -e "${RB_LIVE}/aaa-extra.cfg" ]] || fail "rollback left newly copied aaa-extra.cfg behind"
[[ ! -e "${RB_LIVE}/amxmodx/partial.ini" ]] || fail "rollback left partially copied amxmodx/partial.ini behind"
[[ ! -e "${RB_LIVE}/.cs-restore-old" ]] || fail "rollback left .cs-restore-old behind"

# Phase 1 failure: move fails on banned.cfg after moving amxmodx; unmoved file must stay intact.
set +e
output=$(env PATH="${RB_STUBS}:${PATH}" RB_BIN_DIR="${RB_BIN}" \
    RB_REAL_CP="${RB_REAL_CP}" RB_REAL_MV="${RB_REAL_MV}" \
    RB_LIVE_DIR="${RB_LIVE}" RB_STAGE_DIR="${RB_STAGE}" RB_FAIL_MODE="move" \
    CS_RUNTIME=podman CS_SERVER_IMAGE=busybox \
    bash "${ROOT}/ops/backup-state.sh" --restore "${RB_WORK}/cs-server-state-20200105T000000Z.tar.gz" 2>&1)
status=$?
set -e
expect_die "commit_staging move failure exits non-zero" "Could not swap in"
assert_eq "move rollback keeps unmoved banned.cfg" "orig-ban" "$(cat "${RB_LIVE}/banned.cfg" 2>/dev/null || echo MISSING)"
assert_eq "move rollback restores moved amxmodx/users.ini" "orig-admin" "$(cat "${RB_LIVE}/amxmodx/users.ini" 2>/dev/null || echo MISSING)"
[[ ! -e "${RB_LIVE}/.cs-restore-old" ]] || fail "move rollback left .cs-restore-old behind"

printf 'backup tests passed\n'
