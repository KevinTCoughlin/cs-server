#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Seeded fuzz of the code that turns operator values into config: hostile
# values (spaces, quotes, $ and backticks, newlines, %, backslashes, ; and &,
# a leading -, " +command", unicode, long values, glob characters) go into
# each generator, and a strict reader checks that what comes out means what
# went in. A value is either refused or it round-trips unchanged.
#
#   entrypoint.sh   SERVER_HOSTNAME on the HLDS command line, read the way
#                   hlds_run and the engine read it (tests/fuzz_oracles.py hlds)
#   install.sh      --print-unit Environment= values (fuzz_oracles.py unit),
#                   and CS_HOSTNAME in a seeded server.cfg
#   overlay-host-maps.sh volumes   host file names in the Volume= block
#   ops/cs-server   the launchd plists, from hostile checkout and home paths
#   bootstrap-vps.sh CS_UPDATE_CALENDAR, which becomes the timer's OnCalendar=
#
# FUZZ_SEED (default 1) and FUZZ_ITERATIONS (default 30) pick the run; a
# failure prints the seed and the value. FUZZ_ONLY names a subset of the
# sections (entrypoint install cfg maps plist calendar). FUZZ_SYSTEMD=1 also hands every
# generated unit to Podman's quadlet and `systemd-analyze verify`, in scratch
# directories, when both are installed.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

SEED="${FUZZ_SEED:-1}"
ITERATIONS="${FUZZ_ITERATIONS:-30}"
[[ "${SEED}" =~ ^[0-9]+$ && "${ITERATIONS}" =~ ^[0-9]+$ ]] || fail "FUZZ_SEED and FUZZ_ITERATIONS must be numbers"
RANDOM="${SEED}"
ORACLE="${ROOT}/tests/fuzz_oracles.py"
PY=$(command -v python3) || fail "python3 is required"
BASH_BIN=$(command -v bash)

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
WORK=$(cd "${WORK}" && pwd -P)

# FUZZ_ONLY="entrypoint install cfg maps plist calendar" runs a subset.
want() {
    [[ -z "${FUZZ_ONLY:-}" || " ${FUZZ_ONLY} " == *" $1 "* ]] || return 1
    # entrypoint.sh runs HLDS under util-linux `script` (as in the image).
    # macOS has BSD script; `just test` runs entrypoint_test.sh in Debian there.
    if [[ "$1" == entrypoint && "$(script -V 2>&1 || true)" != *util-linux* ]]; then
        echo "fuzz_config_test: entrypoint section skipped (no util-linux script)"
        return 1
    fi
}

# fuzz_fail <target> <value> <message>
fuzz_fail() {
    printf 'FAIL [seed %s] %s\n  value: %q\n  %s\n' "${SEED}" "$1" "$2" "$3" >&2
    exit 1
}

# --- Values ------------------------------------------------------------------

# shellcheck disable=SC2034,SC2016,SC1003 # read through pick's nameref; literal $, `, \ are the point
HOSTILE=(
    "a b" 'a"b' "a'b" 'a$HOME' 'a$(id)' 'a`id`' $'a\nb' $'a\rb' $'a\tb'
    'a%hb' 'a%2b' '100%' '%%' 'a\b' 'a\nb' 'a\' 'a;quit' 'a&b' '&' '-a' '--help'
    ' +quit' 'a +sv_password x' 'a -b' 'a  b' ' a' 'a ' 'Ünïcødé ☃' '*' '?'
    '[ab]' 'a//b' '#a' 'a#b' ':' 'a:b' '=' 'a=b' '|' '<a>' '{}' '~' '.' '..'
)
# The SERVER_HOSTNAME alphabet, so most values get past validation and reach
# the generator.
TITLE_CHARS='abcXYZ019 ()|#!.,:@&+_-[] '
SAFE_CHARS='abcdefghijklmnopqrstuvwxyz0123456789_'

pick() {
    local -n arr=$1
    printf '%s' "${arr[RANDOM % ${#arr[@]}]}"
}

from_chars() {
    local chars=$1 len=$2 out="" i
    for ((i = 0; i < len; i++)); do
        out+="${chars:RANDOM % ${#chars}:1}"
    done
    printf '%s' "${out}"
}

# random_value [alphabet]: hostile fragments around random text.
random_value() {
    local chars=${1:-${SAFE_CHARS}} out="" n i
    case $((RANDOM % 6)) in
        0) out=$(pick HOSTILE) ;;
        1) out=$(from_chars "${chars}" $((1 + RANDOM % 70))) ;;
        2) out="$(from_chars "${chars}" $((RANDOM % 8)))$(pick HOSTILE)$(from_chars "${chars}" $((RANDOM % 8)))" ;;
        3) out=$(from_chars "${chars}" $((200 + RANDOM % 300))) ;;
        *)
            n=$((1 + RANDOM % 4))
            for ((i = 0; i < n; i++)); do
                out+="$(from_chars "${chars}" $((RANDOM % 5)))$(pick HOSTILE)"
            done
            ;;
    esac
    printf '%s' "${out}"
}

# --- Optional: Podman's quadlet and systemd-analyze --------------------------

QUADLET=/usr/libexec/podman/quadlet
systemd_verify() {
    local unit=$1 what=$2 value=$3 d out
    [[ "${FUZZ_SYSTEMD:-0}" == "1" && -x "${QUADLET}" ]] || return 0
    command -v systemd-analyze >/dev/null 2>&1 || return 0
    d=$(mktemp -d "${WORK}/qv.XXXXXX")
    mkdir -p "${d}/in" "${d}/out" "${d}/xdg"
    cp "${unit}" "${d}/in/fz.container"
    if ! QUADLET_UNIT_DIRS="${d}/in" "${QUADLET}" -user "${d}/out" > "${d}/log" 2>&1 ||
        [[ ! -f "${d}/out/fz.service" ]]; then
        fuzz_fail "${what}" "${value}" "quadlet refused the unit: $(cat "${d}/log")"
    fi
    out=$(XDG_CONFIG_HOME="${d}/xdg" systemd-analyze verify --user --man=no --generators=no \
        "${d}/out/fz.service" 2>&1 | grep -F 'fz.service' | grep -vE 'is not executable|Command .* not found' || true)
    if grep -qE 'fatal|bad unit file|Failed to resolve|Invalid|Unknown' <<< "${out}"; then
        fuzz_fail "${what}" "${value}" "systemd-analyze verify: ${out}"
    fi
    rm -rf "${d}"
}

# --- entrypoint.sh: SERVER_HOSTNAME on the HLDS command line -----------------

# hlds_run (Valve's, in the image) keeps its arguments as PARAMS=$* and runs
# `$HL_CMD` unquoted, so they are split on whitespace and globbed again. The
# stub does the same and stores what hlds_linux would get.
EP="${WORK}/entrypoint"
mkdir -p "${EP}"
cat > "${EP}/hlds_run" <<'EOF'
#!/bin/bash
PARAMS=$*
# shellcheck disable=SC2086 # the unquoted re-split is what hlds_run does
set -- ${PARAMS}
printf '%s\0' "$@" > "${ARGS_FILE}"
exit 17
EOF
chmod +x "${EP}/hlds_run"

entrypoint_run() {
    set +e
    (
        cd "${EP}"
        env HLDS_RUNTIME_DIR="${EP}/runtime" HLDS_STATE_DIR="${EP}/state" \
            HLDS_STATE_DEFAULTS="${EP}/defaults" ARGS_FILE="${EP}/args" BOTS=0 \
            "$@" bash "${ROOT}/entrypoint.sh"
    ) > "${EP}/output" 2>&1
    status=$?
    set -e
}

engine_commands() {
    local -a argv=()
    mapfile -d '' -t argv < "${EP}/args"
    "${PY}" -I "${ORACLE}" hlds "${argv[@]}"
}

entrypoint_run SERVER_HOSTNAME=Baseline
[[ "${status}" -eq 17 ]] || fail "entrypoint baseline did not reach hlds_run: $(cat "${EP}/output")"
baseline=$(engine_commands | "${PY}" -I -c 'import json,sys; print(" ".join(sorted({json.loads(l)[0] for l in sys.stdin})))')

check_title() {
    local title=$1 cmds names
    rm -f "${EP}/args"
    entrypoint_run SERVER_HOSTNAME="${title}"
    if [[ "${status}" -ne 17 ]]; then
        [[ "$(cat "${EP}/output")" == *"SERVER_HOSTNAME must"* ]] ||
            fuzz_fail "entrypoint SERVER_HOSTNAME" "${title}" "refused without the SERVER_HOSTNAME message: $(cat "${EP}/output")"
        return 0
    fi
    cmds=$(engine_commands)
    names=$("${PY}" -I -c 'import json,sys; print(" ".join(sorted({json.loads(l)[0] for l in sys.stdin})))' <<< "${cmds}")
    [[ "${names}" == "${baseline}" ]] ||
        fuzz_fail "entrypoint SERVER_HOSTNAME" "${title}" "the engine runs other commands: ${names} (expected ${baseline})"
    "${PY}" -I -c '
import json, sys
title = sys.argv[1]
cmds = [json.loads(line) for line in sys.stdin]
want = [["localinfo", "sk_hostname", title], ["hostname", title]]
for w in want:
    if w not in cmds:
        got = [c for c in cmds if c and c[0] == w[0] and (w[0] != "localinfo" or c[1:2] == ["sk_hostname"])]
        sys.exit("expected %r, the engine got %r" % (w, got))
' "${title}" <<< "${cmds}" || fuzz_fail "entrypoint SERVER_HOSTNAME" "${title}" "title does not reach the engine intact"
}

if want entrypoint; then
# A title with spaces is the documented case (CHANGELOG: "Christmas Dust2 |
# 24-7 de_dust2_xmas"); " +command" must not become a console command.
check_title 'Christmas Dust2 | 24-7 de_dust2_xmas'
check_title 'Fuzz +sv_password pwned'
check_title ' leading and trailing '
for ((i = 0; i < ITERATIONS; i++)); do
    check_title "$(random_value "${TITLE_CHARS}")"
done
fi

# --- install.sh --print-unit: Environment= values round-trip -----------------

IH="${WORK}/install-home"
mkdir -p "${IH}"
install_unit() {
    set +e
    output=$(env -i PATH="/usr/bin:/bin" HOME="${IH}" CS_SERVER_IMAGE=localhost/cs-server:latest \
        "$@" "${BASH_BIN}" "${ROOT}/install.sh" --print-unit 2>&1)
    status=$?
    set -e
}

# check_env <install VAR> <unit variable> <value> [more install env...]
check_env() {
    local var=$1 name=$2 value=$3 got
    shift 3
    install_unit "$@" "${var}=${value}"
    if [[ "${status}" -ne 0 ]]; then
        [[ "${output}" == *"Invalid"* ]] ||
            fuzz_fail "install.sh ${var}" "${value}" "refused without an Invalid message: ${output}"
        return 0
    fi
    printf '%s\n' "${output}" > "${WORK}/unit.container"
    got=$("${PY}" -I "${ORACLE}" unit "${WORK}/unit.container" 2>&1) ||
        fuzz_fail "install.sh ${var}" "${value}" "unit does not parse: ${got}"
    "${PY}" -I -c '
import json, sys
name, value = sys.argv[1], sys.argv[2]
found = [r["value"] for r in map(json.loads, sys.stdin) if r.get("key") == "Environment" and r.get("name") == name]
if found != [value]:
    sys.exit("Environment %s: expected %r, got %r" % (name, value, found))
' "${name}" "${value}" <<< "${got}" || fuzz_fail "install.sh ${var}" "${value}" "value changed in the unit"
    systemd_verify "${WORK}/unit.container" "install.sh ${var}" "${value}"
}

if want install; then
URL_CHARS='abcz09._~:/?#@!&=+,%-'
for ((i = 0; i < ITERATIONS; i++)); do
    check_env SERVER_HOSTNAME SERVER_HOSTNAME "$(random_value "${TITLE_CHARS}")"
    check_env FASTDL_URL FASTDL_URL "http://$(random_value "${URL_CHARS}")"
    check_env CS_MAP MAP "$(random_value)"
    check_env CS_MAPCYCLE MAPCYCLE "$(random_value)"
    check_env SERVER_IP SERVER_IP "$(random_value '0123456789.')"
    check_env CS_GSLT GSLT "$(random_value 'abcdef0123456789')"
    check_env CS_DOD_PASSWORD DOD_PASSWORD "$(random_value 'aZ09!@#^*_=+.-')" CS_GAME=dod
done
fi

# --- install.sh: CS_HOSTNAME in the server.cfg it seeds ----------------------

# The installer against a stub engine (as in install_test.sh): `run` hands
# back the repository's config as the image would.
STUBS="${WORK}/stubs"
mkdir -p "${STUBS}"
cat > "${STUBS}/podman" <<'EOF'
#!/bin/sh
case "$1" in
    info) echo true ;;
    version) echo 5.4.2 ;;
    run)
        case "$*" in
            *"cd /hlds/cstrike "*) cd "${FAKE_IMAGE_CONFIG}" && tar -cf - server.cfg mapcycle*.txt modes ;;
        esac
        ;;
    image) exit 1 ;;
esac
EOF
# shellcheck disable=SC2016 # the stubs expand their own arguments
printf '#!/bin/sh\n[ "$2" != is-active ]\n' > "${STUBS}/systemctl"
printf '#!/bin/sh\necho Linux\n' > "${STUBS}/uname"
printf '#!/bin/sh\necho 192.0.2.10\n' > "${STUBS}/hostname"
printf '#!/bin/sh\n' > "${STUBS}/sleep"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" != show-user ] || echo Linger=yes\n' > "${STUBS}/loginctl"
chmod +x "${STUBS}"/*

check_cfg_hostname() {
    local value=$1 home="${WORK}/cfg-home" got
    rm -rf "${home}"
    mkdir -p "${home}"
    set +e
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${home}" USER=tester \
        FAKE_IMAGE_CONFIG="${ROOT}/config" CS_SERVER_IMAGE=localhost/cs-server:latest \
        CS_HOSTNAME="${value}" "${BASH_BIN}" "${ROOT}/install.sh" 2>&1 < /dev/null)
    status=$?
    set -e
    if [[ "${status}" -ne 0 ]]; then
        [[ "${output}" == *"Invalid CS_HOSTNAME"* ]] ||
            fuzz_fail "install.sh CS_HOSTNAME" "${value}" "refused without the Invalid message: ${output}"
        return 0
    fi
    # server.cfg is a console script: the engine tokenizes each line.
    got=$("${PY}" -I -c '
import json, subprocess, sys
oracle, path = sys.argv[1], sys.argv[2]
lines = [l for l in open(path, encoding="utf-8") if l.lstrip().startswith("hostname")]
for line in lines:
    out = subprocess.run([sys.executable, "-I", oracle, "hlds", "+" + line.strip()], capture_output=True, text=True, check=True).stdout
    print(out.strip())
' "${ORACLE}" "${home}/.config/cs-server/server.cfg")
    [[ "${got}" == "$("${PY}" -I -c 'import json,sys; print(json.dumps(["hostname", sys.argv[1]]))' "${value}")" ]] ||
        fuzz_fail "install.sh CS_HOSTNAME" "${value}" "server.cfg hostname reads back as ${got}"
}

if want cfg; then
for ((i = 0; i < ITERATIONS / 3 + 1; i++)); do
    check_cfg_hostname "$(random_value "${TITLE_CHARS}")"
done
fi

# --- overlay-host-maps.sh volumes: host file names ---------------------------

# Every Volume= line has to name a file that exists, after systemd resolves
# specifiers, and no nav file is created for a name the block refused.
check_maps_tree() {
    local host="${WORK}/maps-host" name=$1 out got rel
    rm -rf "${host}"
    mkdir -p "${host}/maps" "${host}/sound/fz"
    printf 'x' > "${host}/maps/fz_ok.bsp"
    { printf 'x' > "${host}/maps/fz_${name}.bsp"; } 2>/dev/null || return 0
    { printf 'x' > "${host}/sound/fz/${name}.wav"; } 2>/dev/null || true
    { printf 'x' > "${host}/fz_${name}.wad"; } 2>/dev/null || true
    set +e
    out=$("${BASH_BIN}" "${ROOT}/scripts/overlay-host-maps.sh" volumes --host "${host}" --prefix "${host}" 2>"${WORK}/maps-err")
    status=$?
    set -e
    if [[ "${status}" -ne 0 ]]; then
        fuzz_fail "overlay-host-maps.sh volumes" "${name}" "failed: $(cat "${WORK}/maps-err")"
    fi
    printf '[Container]\nImage=localhost/cs-server:latest\n%s\n' "${out}" > "${WORK}/maps.container"
    got=$("${PY}" -I "${ORACLE}" unit "${WORK}/maps.container" 2>&1) ||
        fuzz_fail "overlay-host-maps.sh volumes" "${name}" "block does not parse: ${got}"
    "${PY}" -I -c '
import json, os, sys
host = sys.argv[1]
for row in map(json.loads, sys.stdin):
    if row.get("key") != "Volume":
        continue
    if not os.path.exists(row["source"]):
        sys.exit("Volume= source %r does not exist on the host" % row["source"])
    if not (row["dest"] == "/maps-local" or row["dest"].startswith("/hlds/cstrike/")):
        sys.exit("Volume= destination %r" % row["dest"])
' "${host}" <<< "${got}" || fuzz_fail "overlay-host-maps.sh volumes" "${name}" "$(cat "${WORK}/maps.container")"
    if [[ -d "${host}/nav" ]]; then
        while IFS= read -r -d '' rel; do
            rel=${rel#"${host}/nav/"}
            [[ "${rel}" =~ ^[A-Za-z0-9_.-]+\.nav$ ]] ||
                fuzz_fail "overlay-host-maps.sh volumes" "${name}" "created a nav file for a refused name: nav/${rel}"
        done < <(find "${host}/nav" -type f -print0)
    fi
    systemd_verify "${WORK}/maps.container" "overlay-host-maps.sh volumes" "${name}"
}

if want maps; then
check_maps_tree 'kz_100%25'
check_maps_tree $'two\nlines'
for ((i = 0; i < ITERATIONS; i++)); do
    value=$(random_value)
    # A file name cannot hold "/" and a map named after a stock one is refused.
    check_maps_tree "${value//\//_}"
done
fi

# --- ops/cs-server: launchd plists from hostile paths ------------------------

# check_plist <directory name>: a checkout and a HOME under that name.
check_plist() {
    local dir=$1 base tree home stubs plist got
    base="${WORK}/plist/${dir}"
    rm -rf "${WORK}/plist"
    mkdir -p "${base}" 2>/dev/null || return 0
    base=$(cd "${base}" && pwd -P)
    tree="${base}/checkout"
    home="${base}/home"
    stubs="${WORK}/plist-stubs"
    mkdir -p "${tree}/ops" "${home}" "${stubs}"
    grep -v '^export PATH=' "${ROOT}/ops/cs-server" > "${tree}/ops/cs-server"
    ln -s "${ROOT}/config" "${tree}/config"
    ln -s "${ROOT}/scripts" "${tree}/scripts"
    ln -s "${ROOT}/ops/launchd" "${tree}/ops/launchd"
    printf '#!/bin/sh\n' > "${stubs}/launchctl"
    printf '#!/bin/sh\n' > "${stubs}/plutil"
    chmod +x "${stubs}"/*
    set +e
    output=$(env PATH="${stubs}:${PATH}" HOME="${home}" "${BASH_BIN}" "${tree}/ops/cs-server" friday enable 2>&1)
    status=$?
    set -e
    # XML 1.0 cannot hold control characters other than tab, CR and newline.
    if [[ "${base}" == *[$'\001'-$'\010'$'\013'$'\014'$'\016'-$'\037']* ]]; then
        [[ "${status}" -ne 0 && "${output}" == *"control character"* ]] ||
            fuzz_fail "ops/cs-server plist" "${dir}" "expected a refusal, got ${status}: ${output}"
        [[ ! -e "${home}/Library/LaunchAgents/com.kevintcoughlin.cs-server.friday.plist" ]] ||
            fuzz_fail "ops/cs-server plist" "${dir}" "a refused plist was left behind"
        return 0
    fi
    [[ "${status}" -eq 0 ]] || fuzz_fail "ops/cs-server plist" "${dir}" "friday enable failed: ${output}"
    plist="${home}/Library/LaunchAgents/com.kevintcoughlin.cs-server.friday.plist"
    got=$("${PY}" -I "${ORACLE}" plist "${plist}" 2>&1) || fuzz_fail "ops/cs-server plist" "${dir}" "${got}"
    "${PY}" -I -c '
import json, sys
tree, home = sys.argv[1], sys.argv[2]
d = json.loads(sys.stdin.read())
want = tree + "/scripts/mode.sh"
if want not in d["ProgramArguments"]:
    sys.exit("ProgramArguments %r does not run %r" % (d["ProgramArguments"], want))
log = home + "/Library/Logs/cs-server/friday.log"
if d["StandardOutPath"] != log:
    sys.exit("StandardOutPath %r, expected %r" % (d["StandardOutPath"], log))
' "${tree}" "${home}" <<< "${got}" || fuzz_fail "ops/cs-server plist" "${dir}" "plist names other paths"
}

if want plist; then
check_plist 'R&D'
check_plist 'a#b'
check_plist 'x\1y'
check_plist 'p<q>'
check_plist 'my--projects'
check_plist 'x__LOGS__y'
check_plist $'cr\rlf\ntab\t'
check_plist $'bell\a'
for ((i = 0; i < ITERATIONS / 3 + 1; i++)); do
    value=$(random_value)
    value=${value//\//_}
    [[ "${value}" != "." && "${value}" != ".." ]] || continue
    check_plist "${value}"
done
fi

# --- bootstrap-vps.sh: CS_UPDATE_CALENDAR ------------------------------------

# The value replaces the timer's OnCalendar= line. It must be one calendar
# expression on one line, or nothing is installed.
OS_FILE="${WORK}/os-release"
printf 'ID=debian\nVERSION_ID="13"\n' > "${OS_FILE}"
check_calendar() {
    local value=$1 expect=$2
    set +e
    output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${OS_FILE}" CS_SSH_PORT=22 \
        CS_UPDATE_CALENDAR="${value}" "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --dry-run 2>&1)
    status=$?
    set -e
    case "${expect}" in
        ok) [[ "${status}" -eq 0 ]] || fuzz_fail "bootstrap CS_UPDATE_CALENDAR" "${value}" "a calendar was refused: ${output}" ;;
        refuse)
            [[ "${status}" -ne 0 && "${output}" == *"Invalid CS_UPDATE_CALENDAR"* ]] ||
                fuzz_fail "bootstrap CS_UPDATE_CALENDAR" "${value}" "accepted (status ${status})"
            ;;
    esac
}

if want calendar; then
check_calendar '*-*-* 04..07:15/20:00 America/Los_Angeles' ok
check_calendar 'Mon..Fri *-*-* 04:15:00' ok
check_calendar 'daily' ok
check_calendar $'*-*-* 04:15:00\nUnit=other.service' refuse
check_calendar 'daily\nUnit=other.service' refuse
check_calendar '%h' refuse
for ((i = 0; i < ITERATIONS; i++)); do
    value="*-*-* 04:15:00$(pick HOSTILE)"
    # Only the characters of calendar syntax can pass; without
    # systemd-analyze the rest of the value is systemd's to judge.
    [[ "${value}" =~ ^[A-Za-z0-9\ *:,./~_+-]+$ ]] && continue
    check_calendar "${value}" refuse
done
fi

echo "fuzz_config_test: ok (seed ${SEED}, ${ITERATIONS} iterations)"
