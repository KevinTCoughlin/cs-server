#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Every map named in config/mapcycle*.txt must be playable: bundled in
# docs/cstrike/maps/ or maps/, shipped with HLDS, or pinned in
# maps/manifest.tsv (with a license note). A missing map makes changelevel
# fail at map end. Pinned maps also stay off FastDL (docs/cstrike/maps/) unless
# their manifest row says fastdl=yes.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
MANIFEST="${ROOT}/maps/manifest.tsv"

# Stock Counter-Strike 1.6 maps installed by HLDS (app 90).
STOCK=" as_oilrig cs_747 cs_assault cs_backalley cs_estate cs_havana cs_italy
cs_militia cs_office cs_siege de_airstrip de_aztec de_cbble de_chateau de_dust
de_dust2 de_inferno de_nuke de_piranesi de_prodigy de_storm de_survivor
de_torn de_train de_vertigo "

pinned=" "
# Split on a non-whitespace separator: with IFS=tab, `read` folds an empty
# column away, so a missing license note would go unnoticed.
while IFS= read -r row; do
    IFS=$'\037' read -r name _url _sum license _attribution _extras fastdl hostdl <<< "${row//$'\t'/$'\037'}"
    [[ -z "${name}" || "${name}" == \#* ]] && continue
    if [[ -z "${license:-}" ]]; then
        printf 'maps/manifest.tsv: %s has no license note\n' "${name}" >&2
        exit 1
    fi
    case "${hostdl:-no}" in
        yes | no | "") ;;
        *)
            printf 'maps/manifest.tsv: %s hostdl must be yes or no\n' "${name}" >&2
            exit 1
            ;;
    esac
    case "${fastdl:-no}" in
        yes) ;;
        no)
            # Not cleared for re-hosting: nothing of it may be published.
            for published in "${ROOT}/docs/cstrike/maps/${name}".*; do
                [[ -e "${published}" ]] || continue
                printf '%s is on FastDL but maps/manifest.tsv does not mark %s fastdl=yes\n' "${published#"${ROOT}"/}" "${name}" >&2
                exit 1
            done
            ;;
        *)
            printf 'maps/manifest.tsv: %s fastdl must be yes or no\n' "${name}" >&2
            exit 1
            ;;
    esac
    pinned+="${name} "
done < "${MANIFEST}"

failed=0
for cycle in "${ROOT}"/config/mapcycle*.txt; do
    while IFS= read -r map || [[ -n "${map}" ]]; do
        map="${map%%[[:space:]]*}"
        [[ -z "${map}" || "${map}" == \;* || "${map}" == /* ]] && continue
        if [[ -f "${ROOT}/docs/cstrike/maps/${map}.bsp" || -f "${ROOT}/maps/${map}.bsp" ]] ||
           [[ "${STOCK}" == *[[:space:]]"${map}"[[:space:]]* || "${pinned}" == *" ${map} "* ]]; then
            continue
        fi
        printf '%s: %s is not bundled, stock or pinned in maps/manifest.tsv\n' "${cycle#"${ROOT}"/}" "${map}" >&2
        failed=1
    done < "${cycle}"
done

[[ "${failed}" -eq 0 ]] || exit 1

# de_dust2_xmas is a defusal map. The Dec 1 to Jan 6 rotation is Nipper's
# knife maps, so it stays on the Dust 2 cycle and off FastDL.
dust_row=$(awk -F '\t' '$1 == "de_dust2_xmas" { print; exit }' "${MANIFEST}")
[[ -n "${dust_row}" ]] || { printf 'de_dust2_xmas is not pinned in maps/manifest.tsv\n' >&2; exit 1; }
IFS=$'\t' read -r _dust_name dust_url dust_sum dust_license _dust_attr dust_extras dust_fastdl dust_hostdl <<< "${dust_row}"
[[ "${dust_url}" == "https://gamebanana.com/dl/316147" ]] || { printf 'de_dust2_xmas url changed\n' >&2; exit 1; }
[[ "${dust_sum}" == "f856ff9df6d13274209d90894de08ef4435a6c6e8091baeb83cb71d1e08472e5" ]] || { printf 'de_dust2_xmas sha256 changed\n' >&2; exit 1; }
[[ "${dust_license}" == "unknown-no-fastdl" && "${dust_fastdl}" == "no" && "${dust_hostdl}" == "yes" ]] || {
    printf 'de_dust2_xmas must stay fastdl=no and hostdl=yes (unknown-no-fastdl)\n' >&2
    exit 1
}
for extra in \
    sound/xmasblock/coolwind2.wav \
    models/xmasblock/lekstok.mdl \
    models/xmasblock/sneeuwman.mdl \
    models/xmasblock/snow_tree.mdl \
    models/xmasblock/traineau_2.mdl \
    gfx/env/arcnbk.tga \
    gfx/env/arcndn.tga \
    gfx/env/arcnft.tga \
    gfx/env/arcnlf.tga \
    gfx/env/arcnrt.tga \
    gfx/env/arcnup.tga
do
    [[ ",${dust_extras}," == *",${extra},"* ]] || {
        printf 'de_dust2_xmas extras missing %s\n' "${extra}" >&2
        exit 1
    }
done
grep -qx 'de_dust2_xmas' "${ROOT}/config/mapcycle-dust2.txt" || {
    printf 'de_dust2_xmas is not on mapcycle-dust2.txt\n' >&2
    exit 1
}
if grep -qx 'de_dust2_xmas' "${ROOT}/config/mapcycle-nipper-xmas.txt"; then
    printf 'de_dust2_xmas does not belong on the Nipper Christmas rotation\n' >&2
    exit 1
fi

printf 'mapcycle tests passed\n'
