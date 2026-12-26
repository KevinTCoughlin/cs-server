#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Regression tests for ops/cs-players (GoldSrc mod=1 layout, bots > players,
# truncated challenge) and ops/cs-server-offsite (propagating rclone copy/delete
# failures while tolerating zero grep matches).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

PLAYERS="${ROOT}/ops/cs-players"
OFFSITE="${ROOT}/ops/cs-server-offsite"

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

python3 -m py_compile "${PLAYERS}"

cat > "${WORK}/peer.py" <<'PY'
import socket
import sys

port_file, pkt, mode = sys.argv[1], sys.argv[2], sys.argv[3]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("127.0.0.1", 0))
with open(port_file, "w", encoding="ascii") as handle:
    handle.write(str(sock.getsockname()[1]))
payload = open(pkt, "rb").read()
_, addr = sock.recvfrom(4096)
if mode == "short-challenge":
    sock.sendto(b"\xff\xff\xff\xffA\x01\x02", addr)
    raise SystemExit(0)
sock.sendto(payload, addr)
PY

start_peer() {
    local pkt="$1" mode="${2:-info}" i=0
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
    output=$(CS_PLAYERS_TIMEOUT=1 python3 "${PLAYERS}" 127.0.0.1 "${port}" 2>"${WORK}/players.err")
    status=$?
    set -e
}

# Build test packets with Python for exact byte control.
python3 - "${WORK}" <<'PY'
import struct
import sys
from pathlib import Path

work = Path(sys.argv[1])

def source_info(players, bots, max_players=32):
    return (
        b"\xff\xff\xff\xffI\x18"
        + b"Test\x00de_dust2\x00cstrike\x00Counter-Strike\x00"
        + struct.pack("<HBBB", 10, players, max_players, bots)
        + b"dln1.1.2.7\x00"
    )

def goldsrc_mod_info(players, bots, vac=1, mod=1):
    pkt = (
        b"\xff\xff\xff\xffm"
        + b"192.0.2.10:27015\x00Test\x00de_dust2\x00cstrike\x00Counter-Strike\x00"
        + bytes([players, 32, 48, ord("d"), ord("l"), 0, mod])
    )
    if mod:
        # GoldSrc S2A_INFO_DETAILED mod block:
        # Link\0, DownloadLink\0, NULL (1 byte), Version (4), Size (4), Type (1), DLL (1)
        pkt += b"https://example.com\x00\x00"
        pkt += b"\x00"  # NULL separator byte
        pkt += struct.pack("<IIBB", 1, 0, 1, 0)
    pkt += bytes([vac, bots])
    return pkt

(work / "gold_mod_bots.pkt").write_bytes(goldsrc_mod_info(players=10, bots=8, vac=1, mod=1))
(work / "gold_mod_one_human.pkt").write_bytes(goldsrc_mod_info(players=1, bots=0, vac=1, mod=1))
(work / "source_bad_bots.pkt").write_bytes(source_info(players=2, bots=5))
(work / "gold_bad_bots.pkt").write_bytes(goldsrc_mod_info(players=1, bots=4, vac=1, mod=0))
bad_separator = bytearray(goldsrc_mod_info(players=1, bots=1))
bad_separator[-13] = ord("X")  # Before 10 bytes of mod fields, VAC and bots.
(work / "gold_bad_separator.pkt").write_bytes(bad_separator)
(work / "gold_missing_bots.pkt").write_bytes(goldsrc_mod_info(players=0, bots=0, mod=0)[:-1])
(work / "empty.pkt").write_bytes(b"")
PY

# 1) GoldSrc mod=1 with 10 players (8 bots, 2 humans) and VAC=1.
start_peer "${WORK}/gold_mod_bots.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "goldsrc mod=1 exit 0" 0 "${status}"
assert_eq "goldsrc mod=1 reads bots past NULL byte" "humans=2 players=10 bots=8 map=de_dust2" "${output}"

# 2) GoldSrc mod=1 with 1 human, 0 bots, VAC=1 must NOT report humans=0.
start_peer "${WORK}/gold_mod_one_human.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "goldsrc mod=1 one human exit 0" 0 "${status}"
assert_eq "goldsrc mod=1 does not confuse VAC byte with bots" "humans=1 players=1 bots=0 map=de_dust2" "${output}"

# 3) bots > players must fail closed with exit 2 (never humans=0).
start_peer "${WORK}/source_bad_bots.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "source bots > players exits 2" 2 "${status}"
assert_contains "source bots > players prints unknown" "$(cat "${WORK}/players.err")" "unknown"

start_peer "${WORK}/gold_bad_bots.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "goldsrc bots > players exits 2" 2 "${status}"
assert_contains "goldsrc bots > players prints unknown" "$(cat "${WORK}/players.err")" "unknown"

start_peer "${WORK}/gold_bad_separator.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "invalid GoldSrc mod separator exits 2" 2 "${status}"
assert_eq "invalid GoldSrc mod separator prints no count" "" "${output}"

# A missing bot count must not be treated as an idle server.
start_peer "${WORK}/gold_missing_bots.pkt"
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "goldsrc missing bot count exits 2" 2 "${status}"
assert_eq "goldsrc missing bot count prints no player count" "" "${output}"

# 4) Truncated challenge reply (< 9 bytes) must exit 2 immediately.
start_peer "${WORK}/empty.pkt" short-challenge
ask_players "$(cat "${WORK}/peer.port")"
stop_peer
assert_eq "truncated challenge exits 2" 2 "${status}"
assert_contains "truncated challenge prints unknown" "$(cat "${WORK}/players.err")" "unknown"

# --- cs-server-offsite: rclone failure propagation --------------------------

STUBS="${WORK}/stubs"
mkdir -p "${STUBS}" "${WORK}/backups" "${WORK}/remote" "${WORK}/home"
printf 'x' > "${WORK}/backups/cs-server-state-20261222T000000Z.tar.gz"

cat > "${STUBS}/rclone" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${RCLONE_CALLS}"
case "$1" in
    copy)
        if [[ "${FAIL_COPY:-0}" == "1" ]]; then
            printf 'ERROR : upload failed\n' >&2
            exit 1
        fi
        exit 0
        ;;
    delete)
        if [[ "${FAIL_DELETE:-0}" == "1" ]]; then
            printf 'ERROR : delete failed\n' >&2
            exit 1
        fi
        exit 0
        ;;
    ls)
        printf '12 cs-server-state-20261222T000000Z.tar.gz\n'
        exit 0
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${STUBS}/rclone"

run_offsite() {
    : > "${WORK}/rclone.calls"
    set +e
    output=$(env -i PATH="${STUBS}:${PATH}" HOME="${WORK}/home" \
        CS_BACKUP_DIR="${WORK}/backups" CS_OFFSITE_REMOTE="${WORK}/remote" \
        RCLONE_CALLS="${WORK}/rclone.calls" \
        "$@" \
        bash "${OFFSITE}" 2>&1)
    status=$?
    set -e
}

# 5) Clean no-op upload/delete (rclone emits no lines matching grep) still succeeds.
run_offsite
assert_eq "offsite succeeds when rclone exits 0 with no grep matches" 0 "${status}"

# 6) rclone copy failure must fail cs-server-offsite and not proceed to delete.
run_offsite FAIL_COPY=1
if [[ "${status}" -eq 0 ]]; then
    fail "offsite swallowed rclone copy failure: ${output}"
fi
assert_not_contains "offsite does not delete after copy fails" "$(cat "${WORK}/rclone.calls")" "delete"

# 7) rclone delete failure must fail cs-server-offsite.
run_offsite FAIL_DELETE=1
if [[ "${status}" -eq 0 ]]; then
    fail "offsite swallowed rclone delete failure: ${output}"
fi

printf 'players_and_offsite_test: ok\n'
