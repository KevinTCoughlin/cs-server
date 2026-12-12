#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Copy a maps/ overlay into the image's game maps directory.
#
#   MAP_POLICY=cleared  published images (the Containerfile default).
#       A map named in the manifest is copied only when scripts/cleared-maps.sh
#       lists it. The Containerfile reads the overlay from a bind mount, so a
#       map that is not cleared never enters an image layer. The copy then
#       has to pass scripts/check-published-maps.sh.
#   MAP_POLICY=local    a private server (just build, compose, Apple container).
#       Copy the overlay as it stands, including maps the operator fetched
#       that are not cleared for redistribution.
#
#   install-maps.sh <src> <dest>
#
# maps/wads/*.wad is copied to the game directory (the parent of <dest>).
# maps/models/<path>.mdl and maps/gfx/env/<name>.tga are copied to the same
# paths under the game directory. A published build (MAP_POLICY=cleared)
# copies one of those only when a fastdl=yes row lists it. The path rules
# match scripts/fetch-maps.sh: no `..`, and only those shapes.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
src=${1:?source directory}
dest=${2:?destination directory}
policy=${MAP_POLICY:-cleared}

case "${policy}" in
    cleared | local) ;;
    *)
        echo "[install-maps] MAP_POLICY must be cleared or local" >&2
        exit 1
        ;;
esac
[[ -d "${src}" ]] || { echo "[install-maps] ${src} is not a directory" >&2; exit 1; }
[[ -d "${dest}" ]] || { echo "[install-maps] ${dest} is not a directory" >&2; exit 1; }

# Drop one trailing .bz2, then one extension: surf_nice_fly.bsp and
# surf_nice_fly_4.bsp.bz2 stay different maps.
map_of() {
    local base=$1
    base=${base%.bz2}
    printf '%s\n' "${base%.*}"
}

# Keep these in step with scripts/fetch-maps.sh.
is_model_extra() {
    [[ "$1" =~ ^models/[A-Za-z0-9_][A-Za-z0-9_/-]*\.mdl$ && "$1" != *..* ]]
}

is_sky_extra() {
    [[ "$1" =~ ^gfx/env/[A-Za-z0-9_][A-Za-z0-9_-]*\.tga$ && "$1" != *..* ]]
}

blocked=" "
if [[ "${policy}" == cleared ]]; then
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        blocked+="${name} "
    done < <(bash "${HERE}/cleared-maps.sh" --uncleared)
fi

shopt -s nullglob dotglob
for path in "${src}"/*; do
    base=${path##*/}
    if [[ ! -f "${path}" && ! -L "${path}" ]]; then
        # wads/, models/ and gfx/ are copied further down, into the game
        # directory rather than into maps/.
        case "${base}" in
            wads | models | gfx) ;;
            *) echo "[install-maps] skipping ${base}: not a file" >&2 ;;
        esac
        continue
    fi
    name=$(map_of "${base}")
    if [[ -n "${name}" && "${blocked}" == *" ${name} "* ]]; then
        echo "[install-maps] not cleared, left out: ${base}"
        continue
    fi
    cp "${path}" "${dest}/${base}"
    if [[ -f "${dest}/${base}" && ! -L "${dest}/${base}" ]]; then
        chmod 644 "${dest}/${base}"
    fi
    if id hlds >/dev/null 2>&1; then
        chown hlds:hlds "${dest}/${base}"
    fi
    echo "[install-maps] copied ${base}"
done

# Wads, models and skies belong in the game directory, not under maps/.
# A published build copies one only when a cleared row lists it. Anything
# else stays out of the image layer. A path that leaves the tree is refused.
game_dir=$(cd "${dest}" && cd .. && pwd)
wad_allowed=" "
overlay_allowed=" "
if [[ "${policy}" == cleared && ( -d "${src}/wads" || -d "${src}/models" || -d "${src}/gfx" ) ]]; then
    extra_manifest="${MAPS_MANIFEST:-$(cd "${HERE}/.." && pwd)/maps/manifest.tsv}"
    [[ -f "${extra_manifest}" ]] || { echo "[install-maps] missing ${extra_manifest}" >&2; exit 1; }
    while IFS= read -r extra_row || [[ -n "${extra_row}" ]]; do
        IFS=$'\037' read -r _extra_name _extra_url _extra_sum _extra_license _extra_attr extra_extras extra_fastdl _extra_hostdl <<< "${extra_row//$'\t'/$'\037'}"
        [[ "${extra_fastdl:-no}" == yes ]] || continue
        [[ -n "${extra_extras}" && "${extra_extras}" != "-" ]] || continue
        extra_list=()
        IFS=',' read -r -a extra_list <<< "${extra_extras}"
        for extra in ${extra_list[@]+"${extra_list[@]}"}; do
            if [[ "${extra}" == *.wad && "${extra}" != */* ]]; then
                wad_allowed+="${extra} "
            elif is_model_extra "${extra}" || is_sky_extra "${extra}"; then
                overlay_allowed+="${extra} "
            fi
        done
    done < "${extra_manifest}"
fi

wad_src="${src}/wads"
if [[ -d "${wad_src}" ]]; then
    for wad_path in "${wad_src}"/*.wad; do
        [[ -f "${wad_path}" ]] || continue
        wad_base=${wad_path##*/}
        if [[ "${policy}" == cleared && "${wad_allowed}" != *" ${wad_base} "* ]]; then
            echo "[install-maps] wad not cleared, left out: ${wad_base}"
            continue
        fi
        cp "${wad_path}" "${game_dir}/${wad_base}"
        chmod 644 "${game_dir}/${wad_base}"
        if id hlds >/dev/null 2>&1; then
            chown hlds:hlds "${game_dir}/${wad_base}"
        fi
        echo "[install-maps] copied ${wad_base} into the game directory"
    done
fi

copy_overlay_tree() {
    local sub=$1 path rel parent own dest_path
    [[ -d "${src}/${sub}" ]] || return 0
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        rel=${path#"${src}/"}
        if [[ "${rel}" == /* || "${rel}" == *..* || "${rel}" == *//* ]]; then
            echo "[install-maps] refusing ${rel}" >&2
            exit 1
        fi
        if ! is_model_extra "${rel}" && ! is_sky_extra "${rel}"; then
            echo "[install-maps] skipping ${rel}: not a models/<path>.mdl or gfx/env/<name>.tga extra" >&2
            continue
        fi
        if [[ "${policy}" == cleared && "${overlay_allowed}" != *" ${rel} "* ]]; then
            echo "[install-maps] extra not cleared, left out: ${rel}"
            continue
        fi
        dest_path="${game_dir}/${rel}"
        case "${dest_path}" in
            "${game_dir}/models/"* | "${game_dir}/gfx/env/"*) ;;
            *)
                echo "[install-maps] refusing ${rel}" >&2
                exit 1
                ;;
        esac
        parent=${dest_path%/*}
        mkdir -p "${parent}"
        cp "${path}" "${dest_path}"
        chmod 644 "${dest_path}"
        if id hlds >/dev/null 2>&1; then
            chown hlds:hlds "${dest_path}"
            own=${rel%/*}
            while [[ "${own}" == */* ]]; do
                chown hlds:hlds "${game_dir}/${own}"
                own=${own%/*}
            done
        fi
        echo "[install-maps] copied ${rel} into the game directory"
    done < <(find "${src}/${sub}" -type f -print | LC_ALL=C sort)
}

copy_overlay_tree models
copy_overlay_tree gfx

if [[ "${policy}" == cleared ]]; then
    check_dirs=("${dest}")
    [[ -d "${game_dir}/models" ]] && check_dirs+=("${game_dir}/models")
    [[ -d "${game_dir}/gfx" ]] && check_dirs+=("${game_dir}/gfx")
    bash "${HERE}/check-published-maps.sh" "${check_dirs[@]}"
fi
