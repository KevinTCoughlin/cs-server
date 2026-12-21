#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Runtime hardening checks:
#   - scripts/healthcheck.sh uses a grep-free /proc loop (1 exec) and answers
#     only when hlds_linux is present and replies to A2A_PING
#   - scripts/metrics.pl sets nosniff/no-store headers and caps request lines
#   - entrypoint.sh sets umask 027
#   - config/server.cfg and config/games/common.cfg disable uploads/cheats/HLTV
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

# 1) healthcheck.sh: no grep dependency, detects hlds_linux via /proc/*/comm
hc=$(cat "${ROOT}/scripts/healthcheck.sh")
assert_not_contains "healthcheck.sh does not invoke grep" "${hc}" "grep "

PROC="${WORK}/proc"
mkdir -p "${PROC}/101" "${PROC}/102"
printf 'bash\n' > "${PROC}/101/comm"
printf 'sleep\n' > "${PROC}/102/comm"

if HLDS_PROC_ROOT="${PROC}" bash "${ROOT}/scripts/healthcheck.sh" 2>/dev/null; then
    fail "healthcheck.sh should fail when hlds_linux is absent"
fi

# Start a local UDP responder for A2A_PING (\xff\xff\xff\xffi -> j)
python3 - "${WORK}" <<'PY' &
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
with open(sys.argv[1] + "/udp_port", "w") as f:
    f.write(str(port))
s.settimeout(5.0)
try:
    data, addr = s.recvfrom(64)
    if data == b"\xff\xff\xff\xffi":
        s.sendto(b"\xff\xff\xff\xffj", addr)
except TimeoutError:
    pass
PY
udp_pid=$!
for _ in $(seq 20); do
    [[ -s "${WORK}/udp_port" ]] && break
    sleep 0.05
done
udp_port=$(cat "${WORK}/udp_port")
printf 'hlds_linux\n' > "${PROC}/102/comm"
PORT="${udp_port}" HLDS_PROC_ROOT="${PROC}" bash "${ROOT}/scripts/healthcheck.sh"
wait "${udp_pid}" || true

# 2) metrics.pl: security headers and bounded request line
PROM="${WORK}/metrics.prom"
printf 'hlds_updated_timestamp_seconds 1700000000\n' > "${PROM}"
perl "${ROOT}/scripts/metrics.pl" 0 127.0.0.1 "${PROM}" > "${WORK}/metrics.log" 2>&1 &
metrics_pid=$!
trap 'kill "${metrics_pid}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT

mport=""
for _ in $(seq 30); do
    if grep -q 'serving http://' "${WORK}/metrics.log" 2>/dev/null; then
        # port 0 binds an ephemeral port; inspect /proc or use a chosen free port
        break
    fi
    sleep 0.05
done
kill "${metrics_pid}" 2>/dev/null || true
wait "${metrics_pid}" 2>/dev/null || true

mport=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
perl "${ROOT}/scripts/metrics.pl" "${mport}" 127.0.0.1 "${PROM}" > "${WORK}/metrics.log" 2>&1 &
metrics_pid=$!
for _ in $(seq 30); do
    if grep -q "serving http://127.0.0.1:${mport}/metrics" "${WORK}/metrics.log" 2>/dev/null; then
        break
    fi
    sleep 0.05
done

resp=$(python3 - "${mport}" <<'PY'
import socket, sys
port = int(sys.argv[1])
with socket.create_connection(("127.0.0.1", port), timeout=3) as c:
    c.sendall(b"GET /metrics HTTP/1.0\r\n\r\n")
    out = b""
    while True:
        chunk = c.recv(4096)
        if not chunk:
            break
        out += chunk
print(out.decode("utf-8", "replace"))

# Oversized line (> 4096 bytes) without newline must not hang or crash
with socket.create_connection(("127.0.0.1", port), timeout=3) as c:
    c.sendall(b"GET /" + b"A" * 8192)
    c.shutdown(socket.SHUT_WR)
    out2 = c.recv(4096)
    assert b"404 Not Found" in out2, out2
PY
)
assert_contains "metrics.pl returns 200 OK" "${resp}" "200 OK"
assert_contains "metrics.pl sets nosniff" "${resp}" "X-Content-Type-Options: nosniff"
assert_contains "metrics.pl sets no-store" "${resp}" "Cache-Control: no-store"
assert_contains "metrics.pl reports hlds_up 1" "${resp}" "hlds_up 1"

# 3) entrypoint.sh umask and server.cfg anti-abuse cvars
assert_contains "entrypoint.sh sets umask 027" "$(cat "${ROOT}/entrypoint.sh")" "umask 027"
for cfg in "${ROOT}/config/server.cfg" "${ROOT}/config/games/common.cfg"; do
    txt=$(cat "${cfg}")
    assert_contains "${cfg} disables uploads" "${txt}" "sv_allowupload 0"
    assert_contains "${cfg} disables cheats" "${txt}" "sv_cheats 0"
    assert_contains "${cfg} disables HLTV proxies" "${txt}" "sv_proxies 0"
    assert_contains "${cfg} sets sv_rcon_minfailures" "${txt}" "sv_rcon_minfailures 5"
done

echo "harden_runtime_test: ok"
