#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Lays out the finished image's links in the Containerfile's last stage: the
# state volume, the navigation meshes, the Steam SDK and the FastDL tree.
#
#   scripts/image-layout.sh
set -euo pipefail

# shellcheck source=/dev/null
. /usr/local/share/cs-server/game.env
cs="/hlds/${GAME}"
amx="${cs}/addons/amxmodx"
share=/usr/local/share/cs-server

# Everything the server writes at run time lives under /hlds/state, so one
# volume there keeps bans, admins, stats and logs across container
# replacement and the rest of the image can be mounted read-only. HLDS and
# AMX Mod X only know their own paths, so those become symlinks into it;
# entrypoint.sh creates the targets. users.ini is the one file with shipped
# content: its default is kept aside to seed a new volume. /hlds/.runtime
# (console FIFO) points into /tmp for the same reason.
install -d -o hlds -g hlds /hlds/state
install -d "${share}"
mv "${amx}/configs/users.ini" "${share}/users.ini"
chmod 644 "${share}/users.ini"
rm -rf "${amx}/logs" "${cs}/logs"
ln -s /hlds/state/banned.cfg "${cs}/banned.cfg"
ln -s /hlds/state/listip.cfg "${cs}/listip.cfg"
ln -s /hlds/state/logs "${cs}/logs"
ln -s /hlds/state/amxmodx/users.ini "${amx}/configs/users.ini"
ln -s /hlds/state/amxmodx/cmdaccess.ini "${amx}/configs/cmdaccess.ini"
ln -s /hlds/state/amxmodx/logs "${amx}/logs"
if [[ -n "${GAME_STATS}" ]]; then
    ln -s "/hlds/state/amxmodx/${GAME_STATS}" "${amx}/data/${GAME_STATS}"
fi
ln -s /hlds/state/amxmodx/vault.ini "${amx}/data/vault.ini"
ln -s /hlds/state/amxmodx/vault "${amx}/data/vault"
ln -s /hlds/state/amxmodx/records "${amx}/data/records"
ln -s /hlds/state/amxmodx/zones "${amx}/data/zones"
ln -s /tmp/hlds-runtime /hlds/.runtime
ln -s /hlds/.runtime/metrics.prom "${amx}/data/metrics.prom"

# The bots write a navigation mesh for any map that ships without one,
# straight to <game>/maps/<map>.nav: each such map gets a link, so the mesh is
# built once and kept. Without it the save fails and the map reloads in a
# loop. Counter-Strike also links one for every pinned map, including a map
# whose bsp is only on the host. The link is not map content, so the publish
# check ignores a symlink into /hlds/state/nav/.
if [[ "${GAME_BOTS}" == 1 ]]; then
    for bsp in "${cs}"/maps/*.bsp; do
        nav="${bsp%.bsp}.nav"
        [[ -e "${nav}" ]] || ln -s "/hlds/state/nav/${nav##*/}" "${nav}"
    done
    if [[ "${GAME}" == cstrike ]]; then
        while IFS= read -r row || [[ -n "${row}" ]]; do
            name="${row%%$'\t'*}"
            case "${name}" in
                "" | \#*) continue ;;
                *) ;;
            esac
            nav="${cs}/maps/${name}.nav"
            # -L too: the loop above may have linked it, and its target does
            # not exist until the server runs.
            [[ -e "${nav}" || -L "${nav}" ]] || ln -s "/hlds/state/nav/${name}.nav" "${nav}"
        done < "${share}/maps-manifest.tsv"
    fi
fi

# Steam SDK link for steamclient.so (fixes Docker Desktop on Windows).
mkdir -p /home/hlds/.steam/sdk32
ln -s /hlds/steamclient.so /home/hlds/.steam/sdk32/steamclient.so
chown -R hlds:hlds /home/hlds

# The FastDL tree (scripts/fastdl.sh serves it): links to what a client
# downloads from a server and to nothing else. No settings, ban lists, admin
# files or plugins.
fastdl="${share}/fastdl/${GAME}"
mkdir -p "${fastdl}"
for dir in maps sound sprites models gfx overviews; do
    [[ ! -d "${cs}/${dir}" ]] || ln -s "${cs}/${dir}" "${fastdl}/${dir}"
done
for wad in "${cs}"/*.wad; do
    [[ ! -e "${wad}" ]] || ln -s "${wad}" "${fastdl}/"
done
test -e "${fastdl}/maps/${GAME_MAP}.bsp"
