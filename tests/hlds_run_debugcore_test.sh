#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Regression test for Valve's hlds_run debugcore() deadlock on a read-only
# root filesystem with DEBUG=0, PID_FILE="", and an open stdin FIFO.
# shellcheck disable=SC2016 # matches literal shell snippets in hlds_run/Containerfile
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR}"' EXIT

FIX_BLOCK=$(sed -n '/chmod +x hlds_linux hlds_run/,/steam_appid.txt/p' "${ROOT}/Containerfile")
if [[ "${FIX_BLOCK}" != *'if test "$DEBUG" -eq 1 ; then'* ]]; then
    echo "Containerfile is missing the hlds_run DEBUG check fix" >&2
    exit 1
fi
if [[ "${FIX_BLOCK}" != *'elif test -n "$PID_FILE" && test -f "$PID_FILE" && test -f "core.$(cat "$PID_FILE")"; then'* ]]; then
    echo "Containerfile is missing the hlds_run empty PID_FILE fix" >&2
    exit 1
fi

# Realistic excerpt of Valve's stock hlds_run debugcore().
cat > "${WORK_DIR}/hlds_run" <<'EOF'
#!/bin/sh
DEBUG=0
PID_FILE=""
DEBUG_LOG="debug.log"
HL="./hlds_linux"
HL_CMD="./hlds_linux"
GDB="true"
CRASH_DEBUG_MSG="crash"

debugcore () {
	exitcode=$1

	if test $exitcode -ne 0; then
		if test -n "$DEBUG" ; then 
			echo "bt" > debug.cmds;
			echo "info locals" >> debug.cmds;
			echo "info sharedlibrary" >> debug.cmds
			echo "info frame" >> debug.cmds;
			echo "----------------------------------------------" >> $DEBUG_LOG
			echo "CRASH: `date`" >> $DEBUG_LOG
			echo "Start Line: $HL_CMD" >> $DEBUG_LOG

			if test -f core ; then
				CORE="core"
			elif test -f core.`cat $PID_FILE`; then
				CORE=core.`cat $PID_FILE`
			elif test -f "$HL.core" ; then
				CORE="$HL.core"
			fi
			
			if test -n "$CORE"; then
				$GDB $HL $CORE -x debug.cmds -batch >> $DEBUG_LOG
			fi
		
			echo "End of crash report" >> $DEBUG_LOG
			echo "----------------------------------------------" >> $DEBUG_LOG
			echo $CRASH_DEBUG_MSG
			rm debug.cmds
		else
			echo "Add \"-debug\" to the $0 command line to generate a debug.log to help with solving this problem"
		fi
	fi
}

debugcore 137
EOF

# Apply the exact sed transformation from Containerfile.
sed -i.bak \
    -e 's|if test -n "\$DEBUG" ; then|if test "$DEBUG" -eq 1 ; then|' \
    -e 's|elif test -f core\.`cat \$PID_FILE`; then|elif test -n "$PID_FILE" \&\& test -f "$PID_FILE" \&\& test -f "core.$(cat "$PID_FILE")"; then|' \
    "${WORK_DIR}/hlds_run"
rm -f "${WORK_DIR}/hlds_run.bak"

grep -qF 'if test "$DEBUG" -eq 1 ; then' "${WORK_DIR}/hlds_run"
grep -qF 'elif test -n "$PID_FILE" && test -f "$PID_FILE" && test -f "core.$(cat "$PID_FILE")"; then' "${WORK_DIR}/hlds_run"

# Run in a read-only directory with an open stdin pipe that never closes.
RO_DIR="${WORK_DIR}/ro"
mkdir -p "${RO_DIR}"
chmod 555 "${RO_DIR}"

FIFO="${WORK_DIR}/stdin.fifo"
mkfifo "${FIFO}"
exec 3<> "${FIFO}"

python3 - "${WORK_DIR}/hlds_run" "${RO_DIR}" "${FIFO}" <<'PY'
import subprocess, sys

script, cwd, fifo = sys.argv[1], sys.argv[2], sys.argv[3]
with open(fifo, "r") as stdin_f:
    res = subprocess.run(
        ["sh", script],
        cwd=cwd,
        stdin=stdin_f,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=2.0,
    )
assert res.returncode == 0, f"unexpected rc={res.returncode}: stderr={res.stderr!r}"
assert "Add \"-debug\"" in res.stdout, f"expected -debug hint, got stdout={res.stdout!r}"
assert "debug.cmds" not in res.stderr, f"debugcore tried to write debug.cmds: {res.stderr!r}"
assert "debug.log" not in res.stderr, f"debugcore tried to write debug.log: {res.stderr!r}"
print("OK: patched debugcore(137) returned promptly with open stdin FIFO and read-only cwd")
PY

exec 3>&-
chmod 755 "${RO_DIR}"
