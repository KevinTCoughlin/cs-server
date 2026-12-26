#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Prepares a stock game for Metamod and AMX Mod X in the Containerfile's
# builder stage. Counter-Strike is left alone: its files come from config/
# and plugins/.
#
#   scripts/stock-game.sh <common.cfg>
#
# Every other game keeps its stock files with three changes: liblist.gam loads
# Metamod, which finds the game library itself; Metamod loads AMX Mod X; and
# server.cfg gets a hostname and the shared settings appended. A stock
# bot_quota line goes: server.cfg runs on every map and would undo the
# entrypoint's BOTS setting.
set -euo pipefail

common="${1:?usage: stock-game.sh <common.cfg>}"

# shellcheck source=/dev/null
. /usr/local/share/cs-server/game.env
if [[ "${GAME}" == cstrike ]]; then
    exit 0
fi

cd /hlds
sed -i 's|^gamedll_linux .*|gamedll_linux "addons/metamod/metamod_i386.so"|' "${GAME}/liblist.gam"
grep -q '^gamedll_linux "addons/metamod/metamod_i386.so"' "${GAME}/liblist.gam"
echo 'linux addons/amxmodx/dlls/amxmodx_mm_i386.so' > "${GAME}/addons/metamod/plugins.ini"
printf '\n; cs-server\nmetrics.amxx\n' >> "${GAME}/addons/amxmodx/configs/plugins.ini"
touch "${GAME}/server.cfg" "${GAME}/mapcycle.txt"
sed -i -e '/^[[:space:]]*hostname[[:space:]]/d' -e '/^[[:space:]]*bot_quota[[:space:]]/d' "${GAME}/server.cfg"
{
    printf '\nhostname "%s"\n' "${GAME_TITLE}"
    cat "${common}"
    if [[ "${GAME_BOTS}" == 1 ]]; then
        printf '\n// Bots play without waiting for a person to join\nbot_join_after_player 0\nbot_quota_mode "fill"\n'
    fi
} >> "${GAME}/server.cfg"
test -f "${GAME}/maps/${GAME_MAP}.bsp"

# tfc.so needs a newer C++ runtime (CXXABI_1.3.8) than the libstdc++ HLDS
# ships beside its binary, which the loader finds first. Without that copy it
# uses the system's 32-bit one, installed by i386-compat.sh.
if [[ "${GAME}" == tfc ]]; then
    rm -f libstdc++.so.6 libgcc_s.so.1
fi

# Valve's files are not all lower case (tfc/events/wpn/Tf_sg.sc) and the
# game asks for them in lower case. On x86 the engine finds them anyway; under
# qemu-i386 on arm64 it does not, and the server dies precaching the first
# map. A lower-case link next to each such file serves both.
find "${GAME}" -path "${GAME}/addons" -prune -o -type f -name '*[A-Z]*' -print0 |
    while IFS= read -r -d '' file; do
        name="${file##*/}"
        link="${file%/*}/${name,,}"
        [[ -e "${link}" ]] || ln -s "${name}" "${link}"
    done
