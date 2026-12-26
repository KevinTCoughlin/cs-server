#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# ops/cs-server (the macOS launchd wrapper) against stubbed `container`,
# `launchctl`, `plutil` and `ipconfig` in a scratch HOME: config seeding, the
# `container run` flags, the rendered launchd agents, and the build/rcon/mode
# plumbing, including two CS_INSTANCE servers with distinct names, ports and
# state folders. Nothing here talks to launchd or a real container.
#
# The script pins its own PATH (launchd starts it with a bare one), so the
# test runs a copy with that one line removed, inside a scratch checkout whose
# config/, scripts/ and ops/launchd/ are the real ones.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
# The script resolves its own location with `readlink -f`.
WORK=$(cd "${WORK}" && pwd -P)
TREE="${WORK}/checkout"
STUBS="${WORK}/stubs"
STATE="${WORK}/state"
LOG="${WORK}/calls"
HOME_DIR="${WORK}/home"
CONFIG="${HOME_DIR}/.config/cs-server"
AGENTS="${HOME_DIR}/Library/LaunchAgents"
LABEL="com.kevintcoughlin.cs-server"
mkdir -p "${TREE}/ops" "${STUBS}"

pinned=$(count_lines "${ROOT}/ops/cs-server" 'export PATH=')
assert_eq "ops/cs-server pins PATH on exactly one line" 1 "${pinned}"
grep -v '^export PATH=' "${ROOT}/ops/cs-server" > "${TREE}/ops/cs-server"
chmod +x "${TREE}/ops/cs-server"
ln -s "${ROOT}/config" "${TREE}/config"
ln -s "${ROOT}/Containerfile" "${TREE}/Containerfile"
ln -s "${ROOT}/scripts" "${TREE}/scripts"
ln -s "${ROOT}/ops/launchd" "${TREE}/ops/launchd"

# `container`: state lives in files so a case can stage "image built",
# "server running" or "builder already up".
cat > "${STUBS}/container" <<'EOF'
#!/bin/sh
printf 'container %s\n' "$*" >> "${CALLS}"
case "$1" in
    list) cat "${STATE}/list" 2>/dev/null ;;
    image)
        if [ "$2" = inspect ]; then
            [ -e "${STATE}/image" ]
        fi
        ;;
    build)
        : > "${STATE}/image"
        # Keep what -f names: the test checks its size and content.
        while [ "$#" -gt 1 ]; do
            if [ "$1" = -f ]; then cp "$2" "${STATE}/containerfile"; fi
            shift
        done
        ;;
esac
EOF
cat > "${STUBS}/launchctl" <<'EOF'
#!/bin/sh
printf 'launchctl %s\n' "$*" >> "${CALLS}"
EOF
printf '#!/bin/sh\necho 192.0.2.20\n' > "${STUBS}/ipconfig"
# Real plutil where there is one (macOS), so the rendered plists are linted.
if ! command -v plutil >/dev/null 2>&1; then
    printf '#!/bin/sh\n' > "${STUBS}/plutil"
fi
chmod +x "${STUBS}"/*

# ops [VAR=value...] [-- args...]: run the wrapper.
ops() {
    local -a env_args=()
    while [[ "$#" -gt 0 && "$1" != "--" ]]; do
        env_args+=("$1")
        shift
    done
    [[ "$#" -eq 0 ]] || shift
    : > "${LOG}"
    set +e
    output=$(env PATH="${STUBS}:${PATH}" HOME="${HOME_DIR}" CALLS="${LOG}" STATE="${STATE}" \
        ${env_args[@]+"${env_args[@]}"} bash "${TREE}/ops/cs-server" "$@" 2>&1)
    status=$?
    set -e
    calls=$(cat "${LOG}")
}

expect_ok() {
    if [[ "${status}" -ne 0 ]]; then
        fail "$1: expected success, got ${status}: ${output}"
    fi
}

# expect_die <description> <message fragment>
expect_die() {
    if [[ "${status}" -eq 0 ]]; then
        fail "$1: expected a failure, but it succeeded: ${output}"
    fi
    assert_contains "$1" "${output}" "$2"
}

# fresh [image] [running] [builder]: new HOME and container state.
fresh() {
    rm -rf "${HOME_DIR}" "${STATE}"
    mkdir -p "${HOME_DIR}" "${STATE}"
    local what
    for what in "$@"; do
        case "${what}" in
            image) : > "${STATE}/image" ;;
            running) printf 'scoutzknivez  localhost/cs-server:latest  linux  arm64  running\n' >> "${STATE}/list" ;;
            builder) printf 'buildkit  builder-shim  linux  arm64  running\n' >> "${STATE}/list" ;;
            *) fail "fresh: unknown state ${what}" ;;
        esac
    done
}

CONFIG_NAMES=(server.cfg)
for f in "${ROOT}"/config/mapcycle*.txt; do
    CONFIG_NAMES+=("${f##*/}")
done

# --- Usage ------------------------------------------------------------------
fresh
ops
assert_eq "no command: exit status" 2 "${status}"
assert_contains "no command: prints usage" "${output}" "cs-server install"
assert_contains "usage names CS_INSTANCE" "${output}" "CS_INSTANCE=<name>"
ops -- frobnicate
assert_eq "unknown command: exit status" 2 "${status}"
assert_eq "unknown command touches nothing" "" "${calls}"

# --- serve: seed config, then `container run` -------------------------------
fresh
ops -- serve
expect_die "serve without an image" "image localhost/cs-server:latest missing"
assert_not_contains "serve without an image starts nothing" "${calls}" "container run"

fresh image
ops -- serve
expect_ok "serve"
run_line=$(grep '^container run ' "${LOG}")
for name in "${CONFIG_NAMES[@]}"; do
    [[ -f "${CONFIG}/${name}" ]] || fail "config not seeded: ${name}"
    perms=$(mode_of "${CONFIG}/${name}")
    assert_eq "${name} permissions" 600 "${perms}"
    assert_contains "serve mounts ${name}" "${run_line}" "-v ${CONFIG}/${name}:/hlds/cstrike/${name}:ro"
done
for f in "${ROOT}"/config/modes/*.cfg; do
    cmp -s "${f}" "${CONFIG}/modes/${f##*/}" || fail "mode config not seeded: ${f##*/}"
done
for flag in "--name scoutzknivez --rm" "-p 27015:27015/udp" "-e PORT=27015" "-m 640M -c 2" \
    "--cap-drop ALL" "--read-only --tmpfs /tmp" "-v ${CONFIG}/modes:/hlds/cstrike/modes:ro" \
    "-v ${CONFIG}/state:/hlds/state"; do
    assert_contains "container run flag" "${run_line}" "${flag}"
done
assert_not_contains "no env file unless one exists" "${run_line}" "--env-file"
if [[ "${run_line}" != *" localhost/cs-server:latest" ]]; then
    fail "container run: the image must be the last argument: ${run_line}"
fi
assert_contains "a stale container is removed first" "${calls}" "container rm -f scoutzknivez"
perms=$(mode_of "${CONFIG}")
assert_eq "config dir permissions" 700 "${perms}"
assert_not_contains "no TCP port is published" "${run_line}" "/tcp"
count=$(count_lines "${CONFIG}/server.cfg" "rcon_password")
assert_eq "no RCON password unless asked for" 0 "${count}"

# Restarts keep the operator's edits, the env file and sizing; CS_RCON=1 adds
# a password once.
printf 'de_dust2\n' > "${CONFIG}/mapcycle.txt"
printf 'MODE=knife\n' > "${CONFIG}/env"
ops CS_RCON=1 -- serve
expect_ok "serve with CS_RCON=1"
password=$(sed -n 's/^rcon_password "\([0-9a-f]*\)"$/\1/p' "${CONFIG}/server.cfg")
assert_eq "RCON password is 48 hex chars" 48 "${#password}"
ops CS_RCON=1 CS_MEMORY=1G CS_CPUS=4 -- serve
expect_ok "serve again"
kept=$(cat "${CONFIG}/mapcycle.txt")
assert_eq "restart keeps an edited mapcycle" "de_dust2" "${kept}"
count=$(count_lines "${CONFIG}/server.cfg" "rcon_password")
assert_eq "restart keeps the one RCON password" 1 "${count}"
assert_contains "env file is passed through" "${calls}" "--env-file ${CONFIG}/env"
assert_contains "VM size can be overridden" "${calls}" "-m 1G -c 4"

# --- install: build if needed, link, render and load the agent --------------
fresh
ops -- install
expect_ok "install"
assert_contains "install builds a missing image" "${calls}" "container build --platform linux/arm64 -t localhost/cs-server:latest --build-arg MAP_POLICY=local -f "
assert_not_contains "no nameserver unless CS_DNS is set" "${calls}" "--dns"
# Apple's builder refuses a Containerfile over 16384 bytes (apple/container#735),
# and some below it: with container 1.8.0 a 15196-byte copy failed ("Stream
# unexpectedly closed") and a 13543-byte one built. Move a long RUN into
# scripts/ rather than raising this.
limit=13312
built="${STATE}/containerfile"
size=$(wc -c < "${built}")
[[ "${size}" -lt "${limit}" ]] || fail "the Containerfile handed to the builder is ${size} bytes; keep it under ${limit} for Apple container"
comments=$(grep -cE '^[[:space:]]*#' "${built}") || true
assert_eq "the built Containerfile has no comment lines" 0 "${comments}"
instructions=$(grep -cE '^(FROM|RUN|COPY|ARG|ENV|USER|WORKDIR|ENTRYPOINT|HEALTHCHECK|EXPOSE|LABEL|STOPSIGNAL|VOLUME|CMD) ' "${ROOT}/Containerfile")
kept=$(grep -cE '^(FROM|RUN|COPY|ARG|ENV|USER|WORKDIR|ENTRYPOINT|HEALTHCHECK|EXPOSE|LABEL|STOPSIGNAL|VOLUME|CMD) ' "${built}")
assert_eq "the built Containerfile keeps every instruction" "${instructions}" "${kept}"
assert_contains "install stops the builder it started" "${calls}" "container builder stop"
link=$(readlink "${HOME_DIR}/.local/bin/cs-server")
assert_eq "install links the CLI" "${TREE}/ops/cs-server" "${link}"
plist=$(cat "${AGENTS}/${LABEL}.plist")
assert_not_contains "agent plist has no placeholders left" "${plist}" "__"
assert_contains "agent runs this checkout" "${plist}" "<string>${TREE}/ops/cs-server</string>"
assert_contains "agent logs under HOME" "${plist}" "<string>${HOME_DIR}/Library/Logs/cs-server/server.log</string>"
assert_contains "agent label stays the default" "${plist}" "<string>${LABEL}</string>"
assert_contains "agent stores the default port" "${plist}" "<string>27015</string>"
assert_contains "agent is bootstrapped" "${calls}" "launchctl bootstrap gui/"
assert_contains "agent is enabled" "${calls}" "/${LABEL}"

fresh image
ops -- install
expect_ok "install with an image"
assert_not_contains "install does not rebuild an existing image" "${calls}" "container build"

fresh builder
ops -- build
expect_ok "build with the builder already up"
assert_not_contains "a builder that was already running is left alone" "${calls}" "builder stop"

# --- CS_DNS: a nameserver for the build and the server -----------------------
fresh image
ops CS_DNS=192.0.2.53 -- build
expect_ok "build with CS_DNS"
assert_contains "CS_DNS reaches the build" "${calls}" "container build --platform linux/arm64 --dns 192.0.2.53 -t "
ops CS_DNS=192.0.2.53 -- serve
expect_ok "serve with CS_DNS"
assert_contains "CS_DNS reaches the server" "${calls}" "--dns 192.0.2.53"
printf 'CS_DNS=2001:db8::53\n' > "${CONFIG}/env"
ops -- build
expect_ok "build with CS_DNS in the env file"
assert_contains "the env file's CS_DNS reaches the build" "${calls}" "--dns 2001:db8::53 "
ops -- serve
expect_ok "serve with CS_DNS in the env file"
assert_contains "the env file's CS_DNS reaches the server" "${calls}" "--dns 2001:db8::53"
ops CS_DNS=resolver.example -- build
expect_die "a CS_DNS that is not an address" "Invalid CS_DNS"
assert_not_contains "an invalid CS_DNS builds nothing" "${calls}" "container build"

fresh
ops CS_KEEP_BUILDER=1 -- build
expect_ok "build with CS_KEEP_BUILDER"
assert_not_contains "CS_KEEP_BUILDER keeps the builder" "${calls}" "builder stop"

# --- rcon and mode ----------------------------------------------------------
fresh image
ops -- rcon say hello
expect_die "rcon while stopped" "scoutzknivez is not running"

fresh image running
ops -- rcon
expect_die "rcon without a command" "usage: cs-server rcon"
ops -- rcon say hello world
expect_ok "rcon"
sent=$(tail -n 1 "${LOG}")
assert_contains "rcon writes to the server FIFO" "${sent}" "container exec scoutzknivez sh -c"
if [[ "${sent}" != *" sh say hello world" ]]; then
    fail "rcon: the words must arrive as one console line: ${sent}"
fi

ops -- mode scoutz
expect_ok "mode"
sent=$(tail -n 1 "${LOG}")
if [[ "${sent}" != "container exec scoutzknivez"*" sh sk_switchmode scoutz mapcycle.txt" ]]; then
    fail "mode: expected a scoutz switch through Apple container, got: ${sent}"
fi
ops -- mode
expect_die "mode without a name" "usage: cs-server mode"

# --- stop / restart ---------------------------------------------------------
ops -- stop
expect_ok "stop"
assert_contains "stop waits out the in-game countdown" "${calls}" "container stop -t 50 scoutzknivez"
assert_contains "stop unloads the agent" "${calls}" "launchctl bootout gui/"

ops -- restart
expect_ok "restart"
assert_contains "restart stops gracefully first" "${calls}" "container stop -t 50 scoutzknivez"
assert_contains "restart kicks the agent" "${calls}" "launchctl kickstart -k gui/"

fresh image
ops -- stop
expect_ok "stop while stopped"
assert_not_contains "nothing to stop when not running" "${calls}" "container stop"

ops -- status
expect_ok "status"
assert_contains "status: container" "${output}" "container:  not running"
assert_contains "status: image" "${output}" "image:      localhost/cs-server:latest"
assert_contains "status: address" "${output}" "connect:    192.0.2.20:27015"

# --- Nipper Friday schedule -------------------------------------------------
fresh image
ops -- friday enable
expect_ok "friday enable"
plist=$(cat "${AGENTS}/${LABEL}.friday.plist")
assert_not_contains "friday plist has no placeholders left" "${plist}" "__"
assert_contains "friday agent runs mode.sh from this checkout" "${plist}" "<string>${TREE}/scripts/mode.sh</string>"
assert_contains "friday label stays the default" "${plist}" "<string>${LABEL}.friday</string>"
assert_contains "friday agent targets the default container" "${plist}" "<string>scoutzknivez</string>"
assert_contains "friday log stays put" "${plist}" "<string>${HOME_DIR}/Library/Logs/cs-server/friday.log</string>"
assert_contains "friday agent is bootstrapped" "${calls}" "launchctl bootstrap gui/"

ops -- friday disable
expect_ok "friday disable"
[[ ! -e "${AGENTS}/${LABEL}.friday.plist" ]] || fail "friday disable left the plist behind"
assert_contains "friday agent is unloaded" "${calls}" "/${LABEL}.friday"

ops -- friday sometimes
expect_die "friday with a bad argument" "usage: cs-server friday"

# --- uninstall keeps config -------------------------------------------------
fresh image running
ops -- install
ops -- uninstall
expect_ok "uninstall"
[[ ! -e "${AGENTS}/${LABEL}.plist" ]] || fail "uninstall left the agent plist behind"
[[ ! -e "${HOME_DIR}/.local/bin/cs-server" ]] || fail "uninstall left the CLI link behind"
[[ -f "${CONFIG}/server.cfg" ]] || fail "uninstall removed the config"
assert_contains "uninstall deletes the image" "${calls}" "container image delete localhost/cs-server:latest"

# --- Several servers on one Mac ---------------------------------------------
# The unnamed server keeps its names. CS_PORT alone moves that server's port.
# Two named instances get distinct containers, ports, state folders and
# launchd labels, and uninstalling one leaves the others.
fresh image
ops -- install
expect_ok "default install beside instances"
printf 'operator-edit\n' > "${CONFIG}/mapcycle.txt"

ops CS_PORT=27018 -- serve
expect_ok "default server on another port"
run_line=$(grep '^container run ' "${LOG}")
assert_contains "port-only change keeps the container name" "${run_line}" "--name scoutzknivez --rm"
assert_contains "port-only change publishes that port" "${run_line}" "-p 27018:27018/udp"
assert_contains "port-only change tells the game that port" "${run_line}" "-e PORT=27018"
assert_contains "port-only change keeps the state folder" "${run_line}" "-v ${CONFIG}/state:/hlds/state"
assert_contains "port-only change keeps the config directory" "${run_line}" "-v ${CONFIG}/server.cfg:/hlds/cstrike/server.cfg:ro"
ops CS_PORT=27018 -- install
expect_ok "reinstall stores the new port"
re_plist=$(cat "${AGENTS}/${LABEL}.plist")
assert_contains "reinstall stores CS_PORT" "${re_plist}" "<string>27018</string>"
assert_contains "reinstall keeps the default label" "${re_plist}" "<string>${LABEL}</string>"
assert_contains "reinstall keeps the default log directory" "${re_plist}" "<string>${HOME_DIR}/Library/Logs/cs-server/server.log</string>"
ops -- install
expect_ok "reinstall without CS_PORT restores 27015"
default_plist=$(cat "${AGENTS}/${LABEL}.plist")
assert_contains "restored agent stores 27015" "${default_plist}" "<string>27015</string>"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- install
expect_ok "install match-2"
assert_not_contains "a second server does not rebuild the shared image" "${calls}" "container build"
MATCH_LABEL="com.kevintcoughlin.cs-server-match-2"
MATCH_CONFIG="${HOME_DIR}/.config/cs-server-match-2"
match_plist=$(cat "${AGENTS}/${MATCH_LABEL}.plist")
assert_not_contains "match-2 plist has no placeholders left" "${match_plist}" "__"
assert_contains "match-2 label" "${match_plist}" "<string>${MATCH_LABEL}</string>"
assert_contains "match-2 agent stores its name" "${match_plist}" "<string>match-2</string>"
assert_contains "match-2 agent stores its port" "${match_plist}" "<string>27016</string>"
assert_contains "match-2 agent runs serve" "${match_plist}" "<string>serve</string>"
assert_contains "match-2 logs are its own" "${match_plist}" "<string>${HOME_DIR}/Library/Logs/cs-server-match-2/server.log</string>"
assert_contains "match-2 agent is enabled" "${calls}" "launchctl enable gui/"
assert_contains "match-2 agent label is enabled" "${calls}" "/${MATCH_LABEL}"
[[ -f "${AGENTS}/${LABEL}.plist" ]] || fail "match-2 install removed the default agent"
assert_eq "match-2 install leaves the default agent" "${default_plist}" "$(cat "${AGENTS}/${LABEL}.plist")"
[[ -f "${MATCH_CONFIG}/server.cfg" && -d "${MATCH_CONFIG}/state" ]] || fail "match-2 config or state was not created"
assert_eq "match-2 install leaves the default mapcycle" "operator-edit" "$(cat "${CONFIG}/mapcycle.txt")"
cmp -s "${ROOT}/config/mapcycle.txt" "${MATCH_CONFIG}/mapcycle.txt" || fail "match-2 mapcycle was not seeded from the repo"

ops CS_INSTANCE=lan1 CS_PORT=27021 -- install
expect_ok "install lan1"
LAN_LABEL="com.kevintcoughlin.cs-server-lan1"
LAN_CONFIG="${HOME_DIR}/.config/cs-server-lan1"
lan_plist=$(cat "${AGENTS}/${LAN_LABEL}.plist")
assert_contains "lan1 label" "${lan_plist}" "<string>${LAN_LABEL}</string>"
assert_contains "lan1 agent stores its port" "${lan_plist}" "<string>27021</string>"
[[ -d "${LAN_CONFIG}/state" ]] || fail "lan1 state folder missing"
[[ -f "${AGENTS}/${MATCH_LABEL}.plist" && -f "${AGENTS}/${LABEL}.plist" ]] || fail "lan1 install removed another agent"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- serve
expect_ok "serve match-2"
run_line=$(grep '^container run ' "${LOG}")
assert_contains "match-2 container name" "${run_line}" "--name cs-server-match-2 --rm"
assert_contains "match-2 published port" "${run_line}" "-p 27016:27016/udp"
assert_contains "match-2 game port" "${run_line}" "-e PORT=27016"
assert_contains "match-2 state folder" "${run_line}" "-v ${MATCH_CONFIG}/state:/hlds/state"
assert_contains "match-2 config mount" "${run_line}" "-v ${MATCH_CONFIG}/server.cfg:/hlds/cstrike/server.cfg:ro"
assert_not_contains "match-2 does not mount the default state" "${run_line}" "-v ${CONFIG}/state:/hlds/state"
assert_not_contains "match-2 does not mount lan1 state" "${run_line}" "-v ${LAN_CONFIG}/state:/hlds/state"
assert_contains "a stale match-2 container is removed first" "${calls}" "container rm -f cs-server-match-2"

ops CS_INSTANCE=lan1 CS_PORT=27021 -- serve
expect_ok "serve lan1"
run_line=$(grep '^container run ' "${LOG}")
assert_contains "lan1 container name" "${run_line}" "--name cs-server-lan1 --rm"
assert_contains "lan1 published port" "${run_line}" "-p 27021:27021/udp"
assert_contains "lan1 game port" "${run_line}" "-e PORT=27021"
assert_contains "lan1 state folder" "${run_line}" "-v ${LAN_CONFIG}/state:/hlds/state"
assert_not_contains "lan1 does not mount match-2 state" "${run_line}" "-v ${MATCH_CONFIG}/state:/hlds/state"

ops -- serve
expect_ok "default serve after the instances"
run_line=$(grep '^container run ' "${LOG}")
assert_contains "default container name is unchanged" "${run_line}" "--name scoutzknivez --rm"
assert_contains "default port is unchanged" "${run_line}" "-p 27015:27015/udp"
assert_contains "default state folder is unchanged" "${run_line}" "-v ${CONFIG}/state:/hlds/state"
assert_eq "default mapcycle survived the other servers" "operator-edit" "$(cat "${CONFIG}/mapcycle.txt")"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- status
expect_ok "match-2 status"
assert_contains "status names the instance" "${output}" "server:     cs-server-match-2"
assert_contains "status shows the instance port" "${output}" "connect:    192.0.2.20:27016"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- rcon say hello
expect_die "match-2 rcon while stopped" "cs-server-match-2 is not running"
printf 'cs-server-match-2  localhost/cs-server:latest  linux  arm64  running\n' >> "${STATE}/list"
ops CS_INSTANCE=match-2 CS_PORT=27016 -- rcon say hello
expect_ok "match-2 rcon"
sent=$(tail -n 1 "${LOG}")
assert_contains "match-2 rcon targets its container" "${sent}" "container exec cs-server-match-2 sh -c"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- mode scoutz
expect_ok "match-2 mode"
sent=$(tail -n 1 "${LOG}")
if [[ "${sent}" != "container exec cs-server-match-2"*" sh sk_switchmode scoutz mapcycle.txt" ]]; then
    fail "match-2 mode: expected a switch of that container, got: ${sent}"
fi

ops CS_INSTANCE=match-2 CS_PORT=27016 -- friday enable
expect_ok "match-2 friday enable"
[[ ! -e "${AGENTS}/${LABEL}.friday.plist" ]] || fail "match-2 friday wrote the default schedule"
fri_plist=$(cat "${AGENTS}/${MATCH_LABEL}.friday.plist")
assert_not_contains "match-2 friday plist has no placeholders left" "${fri_plist}" "__"
assert_contains "match-2 friday label" "${fri_plist}" "<string>${MATCH_LABEL}.friday</string>"
assert_contains "match-2 friday targets its container" "${fri_plist}" "<string>cs-server-match-2</string>"
assert_contains "match-2 friday log" "${fri_plist}" "<string>${HOME_DIR}/Library/Logs/cs-server-match-2/friday.log</string>"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- stop
expect_ok "match-2 stop"
assert_contains "match-2 stop waits out its countdown" "${calls}" "container stop -t 50 cs-server-match-2"
assert_not_contains "match-2 stop does not stop the default container" "${calls}" "container stop -t 50 scoutzknivez"
while IFS= read -r line; do
    [[ "${line}" == *"bootout "* ]] || continue
    [[ "${line}" == *"/${MATCH_LABEL}" || "${line}" == *"/${MATCH_LABEL}.friday" ]] || fail "match-2 stop unloaded another agent: ${line}"
done < "${LOG}"

ops CS_INSTANCE=match-2 CS_PORT=27016 -- uninstall
expect_ok "match-2 uninstall"
[[ ! -e "${AGENTS}/${MATCH_LABEL}.plist" ]] || fail "match-2 uninstall left its agent"
[[ ! -e "${AGENTS}/${MATCH_LABEL}.friday.plist" ]] || fail "match-2 uninstall left its friday agent"
[[ -f "${AGENTS}/${LABEL}.plist" && -f "${AGENTS}/${LAN_LABEL}.plist" ]] || fail "match-2 uninstall removed another agent"
[[ -L "${HOME_DIR}/.local/bin/cs-server" ]] || fail "match-2 uninstall removed the shared command"
[[ -f "${MATCH_CONFIG}/server.cfg" && -d "${MATCH_CONFIG}/state" ]] || fail "match-2 uninstall removed its config or state"
assert_not_contains "match-2 uninstall keeps the shared image" "${calls}" "container image delete"
assert_contains "match-2 uninstall removes its container" "${calls}" "container rm -f cs-server-match-2"
assert_not_contains "match-2 uninstall does not remove the default container" "${calls}" "scoutzknivez"
assert_not_contains "match-2 uninstall does not remove lan1" "${calls}" "cs-server-lan1"

ops -- uninstall
expect_ok "default uninstall leaves a remaining instance"
[[ -L "${HOME_DIR}/.local/bin/cs-server" ]] || fail "default uninstall removed the command another server uses"
[[ ! -e "${AGENTS}/${LABEL}.plist" ]] || fail "default uninstall left its agent"
[[ -f "${AGENTS}/${LAN_LABEL}.plist" ]] || fail "default uninstall removed lan1"
assert_not_contains "default uninstall keeps the image while lan1 is installed" "${calls}" "container image delete"
assert_not_contains "default uninstall does not remove lan1" "${calls}" "cs-server-lan1"
ops CS_INSTANCE=lan1 CS_PORT=27021 -- uninstall
expect_ok "uninstalling the last server removes the shared image"
[[ ! -e "${HOME_DIR}/.local/bin/cs-server" ]] || fail "last uninstall left the command"
[[ ! -e "${AGENTS}/${LAN_LABEL}.plist" ]] || fail "last uninstall left lan1"
assert_contains "last uninstall deletes the image" "${calls}" "container image delete localhost/cs-server:latest"

ops CS_INSTANCE=Match_2 CS_PORT=27016 -- install
expect_die "bad CS_INSTANCE" "Invalid CS_INSTANCE"
[[ ! -e "${HOME_DIR}/.config/cs-server-Match_2" ]] || fail "a rejected instance created a config directory"
assert_eq "a rejected instance touches nothing" "" "${calls}"
ops CS_INSTANCE=-match -- serve
expect_die "CS_INSTANCE cannot start with a hyphen" "Invalid CS_INSTANCE"
ops CS_INSTANCE=match- -- serve
expect_die "CS_INSTANCE cannot end with a hyphen" "Invalid CS_INSTANCE"
ops CS_PORT=80 -- serve
expect_die "privileged CS_PORT" "Invalid CS_PORT"
ops 'CS_PORT=27016;quit' -- serve
expect_die "bad CS_PORT" "Invalid CS_PORT"
ops CS_PORT=65536 -- serve
expect_die "CS_PORT above 65535" "Invalid CS_PORT"
ops CS_INSTANCE= -- serve
expect_ok "empty CS_INSTANCE is the default server"
run_line=$(grep '^container run ' "${LOG}")
assert_contains "empty CS_INSTANCE keeps the default name" "${run_line}" "--name scoutzknivez --rm"
assert_contains "empty CS_INSTANCE keeps the default state" "${run_line}" "-v ${CONFIG}/state:/hlds/state"

printf 'ops tests passed\n'
