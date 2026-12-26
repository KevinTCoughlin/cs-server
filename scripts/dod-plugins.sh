#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Turns on Day of Defeat's stats plugins in the Containerfile's game-dod
# stage and checks its map cycles.
#
#   scripts/dod-plugins.sh
#
# stats.amxx and stats_logging.amxx need DoDX. The addon ships them commented
# out; DoDX itself is in the auto-load section of modules.ini and loads when
# those plugins are enabled. Listing dodx a second time makes Metamod refuse
# it ("already loaded"), so it stays commented. Fail the build if a listed
# map is not in app 90, and say which check failed.
set -euo pipefail

amx=/hlds/dod/addons/amxmodx
ini="${amx}/configs/plugins.ini"

for name in stats.amxx stats_logging.amxx; do
    if [[ ! -f "${amx}/plugins/${name}" ]]; then
        echo "Day of Defeat addon has no ${name}" >&2
        exit 1
    fi
    if grep -q "^${name}" "${ini}"; then
        :
    elif grep -q "^;[[:space:]]*${name}" "${ini}"; then
        sed -i "s/^;[[:space:]]*${name}/${name}/" "${ini}"
    else
        printf '%s\n' "${name}" >> "${ini}"
    fi
done
grep -q '^stats.amxx' "${ini}"
grep -q '^;dodx$' "${amx}/configs/modules.ini"
test -f "${amx}/modules/dodx_amxx_i386.so"
grep -q '^dodmode.amxx' "${ini}" || printf '%s\n' dodmode.amxx >> "${ini}"

for cycle in mapcycle.txt mapcycle-match.txt; do
    while IFS= read -r map || [[ -n "${map}" ]]; do
        case "${map}" in
            "" | //*) continue ;;
            *) ;;
        esac
        map="${map%%[[:space:]]*}"
        if [[ ! -f "/hlds/dod/maps/${map}.bsp" ]]; then
            echo "mapcycle ${cycle} lists ${map}, which app 90 did not install" >&2
            exit 1
        fi
    done < "/hlds/dod/${cycle}"
done
