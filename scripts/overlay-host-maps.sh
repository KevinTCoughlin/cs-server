#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Host maps for a published image that does not contain them.
#
# The movement rotation is not in ghcr.io/.../cs-server-movement (:main is
# MAP_POLICY=cleared, and none of those rows are fastdl=yes). The VPS keeps
# the files in ~/cs-maps (on the deploy user, /home/cs/cs-maps):
#
#   maps/<name>.bsp          and .nav .res .txt
#   sound/ sprites/ models/ gfx/ overviews/
#   <name>.wad               beside those directories
#
# The container root is read-only, so the entrypoint cannot create files
# under /hlds/cstrike/maps, and mounting the whole maps directory would hide
# the stock maps. The game unit bind-mounts each host file onto its own
# path. The same tree is mounted at /maps-local for both containers.
#
# ~/cs-maps is shared. A file another server added (de_dust2_xmas on the
# movement unit, a climb bsp on the Christmas unit) is not this unit's to
# mount. apply warns and skips it. A file this server's mapcycle uses — the
# map's .bsp .res .txt .nav .wad, or an extra from maps/manifest.tsv — that
# is not visible still exits 1. With no mapcycle to read (MAPCYCLE unset and
# MODE not climb, surf, auto or movement), every host file is still required.
#
# FastDL does not get those file mounts. fastdl.sh builds a serve tree that
# adds a host file when maps/manifest.tsv marks the row fastdl=yes (public
# redistribution) or hostdl=yes (this server's own download URL). A fastdl=no
# row without hostdl=yes stays off the sidecar. The climb maps stay off.
# hostdl does not put a map in the image, the git repo, or GitHub Pages.
#
#   overlay-host-maps.sh quadlet-block [--fastdl]
#   overlay-host-maps.sh volumes --host DIR --game NAME --prefix PREFIX
#   overlay-host-maps.sh install-unit FILE [--fastdl]
#   overlay-host-maps.sh apply          # entrypoint: link or require mounts
#   overlay-host-maps.sh stage          # fastdl: print the serve root
#
# MAPS_LOCAL, MAPS_MANIFEST, MAPS_HOST, HLDS_ROOT and MAPS_STAGE_ROOT override
# the defaults. Sourced by entrypoint.sh, fastdl.sh and install.sh; the
# command line is for the host and the tests.
set -euo pipefail

MAPS_UNIT_PREFIX="${MAPS_UNIT_PREFIX:-%h/cs-maps}"
MAPS_CLEARED=" "
MAPS_CLEARED_EXTRAS=" "
MAPS_HOSTDL=" "
MAPS_HOSTDL_EXTRAS=" "
# " name|rel " for every manifest extra, including fastdl=no rows.
MAPS_ALL_EXTRAS=" "
MAPS_UNIT_NAMES=" "
MAPS_UNIT_CYCLE=""
MAPS_MANIFEST_LOADED=0

maps_die() {
    echo "[maps] $*" >&2
    return 1
}

maps_here() {
    cd "$(dirname "${BASH_SOURCE[0]}")" && pwd
}

# A map name the dedicated server already ships, or that this repo bakes in
# from docs/cstrike/maps. A host file must not be mounted over it.
maps_is_stock() {
    case "$1" in
        scoutzknivez | scoutzknivez_2k | scoutzknivez_bender | \
            de_dust | de_dust2 | de_aztec | de_inferno | de_nuke | de_cbble | \
            de_train | de_prodigy | de_chateau | de_piranesi | \
            cs_assault | cs_italy | cs_office | cs_militia | cs_siege | \
            as_oilrig | as_tundra)
            return 0
            ;;
    esac
    return 1
}

maps_name_of() {
    local base=$1
    base=${base%.bz2}
    case "${base}" in
        *.bsp | *.nav | *.res | *.txt | *.wad) printf '%s\n' "${base%.*}" ;;
        *) printf '\n' ;;
    esac
}

maps_valid_rel() {
    local rel=$1
    [[ -n "${rel}" && "${rel}" != /* ]] || return 1
    case "/${rel}/" in
        */../* | */./*) return 1 ;;
    esac
    case "${rel}" in
        .* | */.*) return 1 ;;
    esac
    case "${rel}" in
        maps/* | sound/* | sprites/* | models/* | gfx/* | overviews/*)
            [[ "${rel}" =~ ^[A-Za-z0-9_./-]+$ ]] || return 1
            ;;
        *.wad)
            [[ "${rel}" != */* && "${rel}" =~ ^[A-Za-z0-9_.-]+\.wad$ ]] || return 1
            ;;
        *) return 1 ;;
    esac
}

maps_load_manifest() {
    [[ "${MAPS_MANIFEST_LOADED}" -eq 1 ]] && return 0
    local manifest="${MAPS_MANIFEST:-}" row name extras fastdl hostdl extra
    local -a extra_list=()
    if [[ -z "${manifest}" && -f /usr/local/share/cs-server/maps-manifest.tsv ]]; then
        manifest=/usr/local/share/cs-server/maps-manifest.tsv
    fi
    if [[ -z "${manifest}" ]]; then
        manifest="$(maps_here)/../maps/manifest.tsv"
    fi
    [[ -f "${manifest}" ]] || maps_die "manifest not found: ${manifest}" || return 1
    MAPS_CLEARED=" "
    MAPS_CLEARED_EXTRAS=" "
    MAPS_HOSTDL=" "
    MAPS_HOSTDL_EXTRAS=" "
    MAPS_ALL_EXTRAS=" "
    while IFS= read -r row || [[ -n "${row}" ]]; do
        # A non-whitespace separator: IFS=tab would fold an empty column away.
        # hostdl is optional. A row that stops at fastdl leaves it empty.
        IFS=$'\037' read -r name _url _sum _license _attr extras fastdl hostdl <<< "${row//$'\t'/$'\037'}"
        [[ -z "${name}" || "${name}" == \#* ]] && continue
        if [[ "${fastdl:-no}" == yes ]]; then
            MAPS_CLEARED+="${name} "
        fi
        if [[ "${hostdl:-no}" == yes ]]; then
            MAPS_HOSTDL+="${name} "
        fi
        if [[ -n "${extras}" && "${extras}" != "-" ]]; then
            extra_list=()
            IFS=',' read -r -a extra_list <<< "${extras}"
            for extra in "${extra_list[@]}"; do
                [[ -n "${extra}" ]] || continue
                MAPS_ALL_EXTRAS+="${name}|${extra} "
                if [[ "${fastdl:-no}" == yes ]]; then
                    MAPS_CLEARED_EXTRAS+="${extra} "
                fi
                if [[ "${hostdl:-no}" == yes ]]; then
                    MAPS_HOSTDL_EXTRAS+="${extra} "
                fi
            done
        fi
    done < "${manifest}"
    MAPS_MANIFEST_LOADED=1
}

maps_cleared_name() {
    [[ "${MAPS_CLEARED}" == *" ${1} "* ]]
}

# Public redistribution. A host file is on the published allowlist only when
# its row is fastdl=yes, or it is an extra of such a row.
maps_fastdl_allows() {
    local rel=$1 name
    maps_load_manifest || return 1
    case "${rel}" in
        maps/*)
            name=$(maps_name_of "${rel##*/}")
            [[ -n "${name}" ]] || return 1
            maps_cleared_name "${name}"
            return
            ;;
    esac
    [[ "${MAPS_CLEARED_EXTRAS}" == *" ${rel} "* ]]
}

# The operator's sidecar. fastdl=yes still serves. hostdl=yes serves this
# server's own download URL without clearing the map for an image or Pages.
# A file the manifest does not list stays off.
maps_sidecar_allows() {
    local rel=$1 name
    if maps_fastdl_allows "${rel}"; then
        return 0
    fi
    maps_load_manifest || return 1
    case "${rel}" in
        maps/*)
            name=$(maps_name_of "${rel##*/}")
            [[ -n "${name}" ]] || return 1
            [[ "${MAPS_HOSTDL}" == *" ${name} "* ]]
            return
            ;;
    esac
    [[ "${MAPS_HOSTDL_EXTRAS}" == *" ${rel} "* ]]
}

# Print one relative path per line. Symlinks that leave the tree are dropped.
# find hands over NUL-separated names: a name with a newline in it would
# otherwise come out as two paths that do not exist. Such a name is printed
# with the newline as "?", which maps_valid_rel refuses.
maps_list_host() {
    local host=$1 path rel resolved
    [[ -d "${host}" ]] || return 0
    while IFS= read -r -d '' path; do
        [[ -n "${path}" ]] || continue
        rel=${path#"${host}/"}
        rel=${rel//$'\n'/?}
        if [[ -L "${path}" ]]; then
            resolved=$(readlink -f "${path}" 2>/dev/null || true)
            case "${resolved}" in
                "${host}/"*) ;;
                *) continue ;;
            esac
        fi
        printf '%s\n' "${rel}"
    done < <(find "${host}" -mindepth 1 \( -type f -o -type l \) -print0 | LC_ALL=C sort -z)
}

maps_require_host() {
    local host=${1:-${MAPS_LOCAL:-}} resolved
    if [[ -z "${host}" || ! -d "${host}" ]]; then
        maps_die "MAPS_LOCAL=${host:-<unset>} is not a directory. Bind-mount the host maps read-only (Volume=%h/cs-maps:/maps-local:ro,Z). Populate ~/cs-maps with: just fetch-maps-host" || return 1
    fi
    # The container user is not the host owner. Mode 700 (mktemp) is invisible
    # to it. fetch-maps-host.sh leaves directories 755 and files 644.
    if [[ ! -r "${host}" || ! -x "${host}" ]]; then
        maps_die "MAPS_LOCAL=${host} is not readable by uid $(id -u). Directories in ~/cs-maps must be mode 755 and files mode 644." || return 1
    fi
    resolved=$(cd "${host}" && pwd) || {
        maps_die "MAPS_LOCAL=${host} is not readable by uid $(id -u). Directories in ~/cs-maps must be mode 755 and files mode 644." || return 1
    }
    MAPS_LOCAL=${resolved}
}

maps_count_bsps() {
    local host=$1 rel count=0
    while IFS= read -r rel; do
        case "${rel}" in
            maps/*.bsp) count=$((count + 1)) ;;
        esac
    done < <(maps_list_host "${host}")
    printf '%s\n' "${count}"
}

# Where this server's mapcycle file is. The image keeps it under the game
# directory. A host checkout (fetch-maps-host.sh) keeps it in config/.
maps_cycle_path() {
    local cycle=$1 game=${GAME:-cstrike} here
    if [[ "${cycle}" == /* && -f "${cycle}" ]]; then
        printf '%s\n' "${cycle}"
        return 0
    fi
    if [[ -f "${game}/${cycle}" ]]; then
        printf '%s\n' "${game}/${cycle}"
        return 0
    fi
    if [[ -f "${cycle}" ]]; then
        printf '%s\n' "${cycle}"
        return 0
    fi
    here=$(maps_here)
    if [[ -f "${here}/../config/${cycle}" ]]; then
        printf '%s\n' "${here}/../config/${cycle}"
        return 0
    fi
    return 1
}

# Maps this unit plays. MAPCYCLE names the file; MODE supplies the same
# default the entrypoint uses when the unit did not. Returns 1 when there
# is nothing to scope to, and apply then requires every host file.
maps_unit_scope() {
    local cycle="" path name
    MAPS_UNIT_NAMES=" "
    MAPS_UNIT_CYCLE=""
    if [[ -n "${MAPCYCLE:-}" ]]; then
        cycle="${MAPCYCLE}"
    else
        case "${MODE:-}" in
            auto | movement) cycle="mapcycle-movement.txt" ;;
            climb | surf) cycle="mapcycle-${MODE}.txt" ;;
            *) return 1 ;;
        esac
    fi
    path=$(maps_cycle_path "${cycle}") || return 1
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        [[ "${name}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || continue
        if [[ "${MAPS_UNIT_NAMES}" != *" ${name} "* ]]; then
            MAPS_UNIT_NAMES+="${name} "
        fi
    done < <(awk '!/^[[:space:]]*($|;|\/)/ { print $1 }' "${path}")
    if [[ -n "${MAP:-}" && "${MAP}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
        if [[ "${MAPS_UNIT_NAMES}" != *" ${MAP} "* ]]; then
            MAPS_UNIT_NAMES+="${MAP} "
        fi
    fi
    [[ "${MAPS_UNIT_NAMES}" != " " ]] || return 1
    MAPS_UNIT_CYCLE="${cycle}"
}

# A host path this unit has to mount: a cycle map's own files, or a manifest
# extra of one of those maps. Stock names are refused earlier.
maps_rel_required() {
    local rel=$1 name unit
    local -a units=()
    case "${rel}" in
        maps/*)
            name=$(maps_name_of "${rel##*/}")
            [[ -n "${name}" && "${MAPS_UNIT_NAMES}" == *" ${name} "* ]]
            return
            ;;
        *.wad)
            name="${rel%.wad}"
            if [[ "${MAPS_UNIT_NAMES}" == *" ${name} "* ]]; then
                return 0
            fi
            ;;
    esac
    maps_load_manifest || return 1
    # shellcheck disable=SC2206 # map names have no whitespace
    units=(${MAPS_UNIT_NAMES})
    for unit in "${units[@]}"; do
        [[ -n "${unit}" ]] || continue
        if [[ "${MAPS_ALL_EXTRAS}" == *" ${unit}|${rel} "* ]]; then
            return 0
        fi
    done
    return 1
}

# Game container. Writable destination: symlink the host file in, and never
# replace a file that is already there (stock and baked maps stay). Read-only
# destination: a file this server's mapcycle uses has to be visible. A file
# that belongs to another server is a warning.
maps_apply_game() {
    local rel dest parent name bsps=0 linked=0 visible=0 skipped=0 scoped=0
    [[ -n "${MAPS_LOCAL:-}" ]] || return 0
    maps_require_host "${MAPS_LOCAL}" || return 1
    bsps=$(maps_count_bsps "${MAPS_LOCAL}")
    if [[ "${bsps}" -eq 0 ]]; then
        maps_die "${MAPS_LOCAL}/maps has no .bsp files. Populate ~/cs-maps with: just fetch-maps-host" || return 1
    fi
    if maps_unit_scope; then
        scoped=1
        maps_load_manifest || return 1
    fi
    while IFS= read -r rel; do
        # Placeholder meshes are mounted writable below, not as game files.
        case "${rel}" in
            nav/*.nav) continue ;;
        esac
        if ! maps_valid_rel "${rel}"; then
            case "/${rel}/" in
                */../*)
                    maps_die "refusing host path ${rel}" || return 1
                    ;;
            esac
            echo "[maps] skipping ${rel}: not a maps/, sound/, sprites/, models/, gfx/, overviews/ or .wad file" >&2
            continue
        fi
        case "${rel}" in
            maps/*)
                name=$(maps_name_of "${rel##*/}")
                if [[ -n "${name}" ]] && maps_is_stock "${name}"; then
                    maps_die "refusing ${rel}: that map is already in the image and a host file must not hide it" || return 1
                fi
                ;;
        esac
        dest="${GAME:-cstrike}/${rel}"
        if [[ -e "${dest}" || -L "${dest}" ]]; then
            visible=$((visible + 1))
            continue
        fi
        parent=${dest%/*}
        if [[ ! -d "${parent}" ]]; then
            mkdir -p "${parent}" 2>/dev/null || true
        fi
        if [[ -d "${parent}" && -w "${parent}" ]]; then
            ln -s "${MAPS_LOCAL}/${rel}" "${dest}"
            linked=$((linked + 1))
            continue
        fi
        if [[ "${scoped}" -eq 1 ]] && ! maps_rel_required "${rel}"; then
            echo "[maps] skipping ${rel}: not part of this server's mapcycle (${MAPS_UNIT_CYCLE})" >&2
            skipped=$((skipped + 1))
            continue
        fi
        maps_die "${rel} is not visible at ${dest} and that directory is not writable. Add a file mount: Volume=${MAPS_UNIT_PREFIX}/${rel}:/hlds/${GAME:-cstrike}/${rel}:ro,Z" || return 1
    done < <(maps_list_host "${MAPS_LOCAL}")
    if [[ "${skipped}" -gt 0 ]]; then
        echo "[maps] ${bsps} host map(s) under ${MAPS_LOCAL} (${visible} already visible, ${linked} linked, ${skipped} skipped)"
    else
        echo "[maps] ${bsps} host map(s) under ${MAPS_LOCAL} (${visible} already visible, ${linked} linked)"
    fi
}

maps_stage_dir() {
    local rel=$1 image dest src sub
    image="${HLDS_ROOT:-/hlds}/${GAME:-cstrike}/${rel}"
    dest="${MAPS_STAGE}/${GAME:-cstrike}/${rel}"
    mkdir -p "${dest}"
    if [[ -d "${image}" ]]; then
        while IFS= read -r src; do
            [[ -n "${src}" ]] || continue
            sub=${src#"${image}/"}
            if [[ "${sub}" == */* ]]; then
                mkdir -p "${dest}/${sub%/*}"
            fi
            ln -s "${src}" "${dest}/${sub}"
        done < <(find "${image}" \( -type f -o -type l \) -print | LC_ALL=C sort)
    fi
}

maps_add_host_file() {
    local rel=$1 dest parent
    dest="${MAPS_STAGE}/${GAME:-cstrike}/${rel}"
    if [[ -e "${dest}" || -L "${dest}" ]]; then
        echo "[fastdl] kept image file ${rel}" >&2
        return 0
    fi
    parent=${dest%/*}
    mkdir -p "${parent}"
    ln -s "${MAPS_LOCAL}/${rel}" "${dest}"
    echo "[fastdl] serving host file ${rel}" >&2
}

# Print the directory busybox httpd should serve. Image files stay. A host
# file is added when its row is fastdl=yes or hostdl=yes.
maps_stage_fastdl() {
    local rel name dir needed wad
    local -a dirs=(maps sound sprites models gfx overviews)
    maps_require_host "${MAPS_LOCAL:-}" || return 1
    if [[ "$(maps_count_bsps "${MAPS_LOCAL}")" -eq 0 ]]; then
        maps_die "${MAPS_LOCAL}/maps has no .bsp files. Populate ~/cs-maps with: just fetch-maps-host" || return 1
    fi
    maps_load_manifest || return 1
    MAPS_STAGE=${MAPS_STAGE_ROOT:-/tmp/fastdl-root}
    case "${MAPS_STAGE}" in
        /*/*) ;;
        *) maps_die "MAPS_STAGE_ROOT must be an absolute path with a parent" || return 1 ;;
    esac
    local stage_parent=${MAPS_STAGE%/*}
    if [[ ! -d "${stage_parent}" || ! -w "${stage_parent}" ]]; then
        maps_die "${stage_parent} is not writable. The FastDL unit needs Tmpfs=/tmp so cleared host maps can be added without publishing fastdl=no files." || return 1
    fi
    rm -rf "${MAPS_STAGE}"
    mkdir -p "${MAPS_STAGE}/${GAME:-cstrike}"

    needed=" "
    while IFS= read -r rel; do
        maps_valid_rel "${rel}" || continue
        if maps_sidecar_allows "${rel}"; then
            case "${rel}" in
                */*) needed+="${rel%%/*} " ;;
            esac
            continue
        fi
        case "${rel}" in
            maps/*)
                name=$(maps_name_of "${rel##*/}")
                [[ -n "${name}" ]] || continue
                case "${rel##*/}" in
                    *.bsp | *.bsp.bz2)
                        echo "[fastdl] not serving ${name} (fastdl=no)" >&2
                        ;;
                esac
                ;;
            *)
                echo "[fastdl] not serving ${rel} (not cleared for FastDL)" >&2
                ;;
        esac
    done < <(maps_list_host "${MAPS_LOCAL}")

    for dir in "${dirs[@]}"; do
        if [[ "${needed}" == *" ${dir} "* ]]; then
            maps_stage_dir "${dir}"
        elif [[ -d "${HLDS_ROOT:-/hlds}/${GAME:-cstrike}/${dir}" ]]; then
            ln -s "${HLDS_ROOT:-/hlds}/${GAME:-cstrike}/${dir}" "${MAPS_STAGE}/${GAME:-cstrike}/${dir}"
        fi
    done

    shopt -s nullglob
    for wad in "${HLDS_ROOT:-/hlds}/${GAME:-cstrike}"/*.wad; do
        [[ -e "${wad}" || -L "${wad}" ]] || continue
        ln -s "${wad}" "${MAPS_STAGE}/${GAME:-cstrike}/${wad##*/}"
    done
    shopt -u nullglob

    while IFS= read -r rel; do
        maps_valid_rel "${rel}" || continue
        maps_sidecar_allows "${rel}" || continue
        maps_add_host_file "${rel}"
    done < <(maps_list_host "${MAPS_LOCAL}")

    printf '%s\n' "${MAPS_STAGE}"
}

# A host bsp that did not ship a mesh. The file is created empty (mode 666)
# and mounted writable, without :ro, over maps/<name>.nav. The container user
# is not the host owner, and a read-only root cannot replace a symlink, so
# ZBot writes this file in place. A maps/<name>.nav that already exists is
# the mesh from the archive and stays on the read-only file mount.
maps_ensure_nav_file() {
    local host=$1 name=$2 path
    path="${host}/nav/${name}.nav"
    if [[ -e "${path}" && ! -f "${path}" ]]; then
        maps_die "${path} exists and is not a file" || return 1
    fi
    mkdir -p "${host}/nav"
    if [[ ! -e "${path}" ]]; then
        : > "${path}"
    fi
    chmod 666 "${path}"
}

maps_nav_volume() {
    local prefix=$1 game=$2 name=$3
    printf 'Volume=%s/nav/%s.nav:/hlds/%s/maps/%s.nav:Z\n' \
        "${prefix}" "${name}" "${game}" "${name}"
}

maps_quadlet_block() {
    local fastdl=${1:-0} name root here
    here=$(maps_here)
    root=$(cd "${here}/.." && pwd)
    printf '%s\n' "# maps-local: begin"
    printf 'Volume=%s:/maps-local:ro,Z\n' "${MAPS_UNIT_PREFIX}"
    if [[ "${fastdl}" -eq 0 ]]; then
        while IFS= read -r name; do
            [[ -n "${name}" ]] || continue
            if maps_is_stock "${name}"; then
                maps_die "rotation map ${name} is already in the image" || return 1
            fi
            printf 'Volume=%s/maps/%s.bsp:/hlds/cstrike/maps/%s.bsp:ro,Z\n' \
                "${MAPS_UNIT_PREFIX}" "${name}" "${name}"
            maps_nav_volume "${MAPS_UNIT_PREFIX}" cstrike "${name}"
        done < <(bash "${root}/scripts/movement-maps.sh")
    fi
    printf '%s\n' "Environment=MAPS_LOCAL=/maps-local"
    printf '%s\n' "# maps-local: end"
}

# Scan a populated host directory and print the game unit's block. Refuses a
# file that would cover a stock map. Does not print fastdl=no file mounts for
# the sidecar: pass nothing, the sidecar block is quadlet-block --fastdl.
maps_volume_block() {
    local host=$1 game=$2 prefix=$3 rel name bsps=0
    [[ -d "${host}" ]] || maps_die "${host} is not a directory. Populate ~/cs-maps with: just fetch-maps-host" || return 1
    host=$(cd "${host}" && pwd)
    bsps=$(maps_count_bsps "${host}")
    if [[ "${bsps}" -eq 0 ]]; then
        maps_die "${host}/maps has no .bsp files. Populate it with: just fetch-maps-host" || return 1
    fi
    printf '%s\n' "# maps-local: begin"
    printf 'Volume=%s:/maps-local:ro,Z\n' "${prefix}"
    while IFS= read -r rel; do
        if ! maps_valid_rel "${rel}"; then
            case "/${rel}/" in
                */../*) maps_die "refusing host path ${rel}" || return 1 ;;
            esac
            echo "[maps] skipping ${rel}" >&2
            continue
        fi
        case "${rel}" in
            nav/*.nav) continue ;;
            maps/*)
                name=$(maps_name_of "${rel##*/}")
                if [[ -n "${name}" ]] && maps_is_stock "${name}"; then
                    maps_die "refusing ${rel}: that map is already in the image and a host file must not hide it" || return 1
                fi
                ;;
        esac
        printf 'Volume=%s/%s:/hlds/%s/%s:ro,Z\n' "${prefix}" "${rel}" "${game}" "${rel}"
    done < <(maps_list_host "${host}")
    while IFS= read -r rel; do
        case "${rel}" in
            maps/*.bsp) ;;
            *) continue ;;
        esac
        # The same rule as the file mounts above: a name they skipped gets
        # no mesh either. Its nav line would carry the same characters (a %
        # that systemd reads as a specifier, a space, a quote).
        maps_valid_rel "${rel}" || continue
        name=$(maps_name_of "${rel##*/}")
        [[ -n "${name}" ]] || continue
        if [[ -f "${host}/maps/${name}.nav" ]]; then
            continue
        fi
        maps_ensure_nav_file "${host}" "${name}" || return 1
        maps_nav_volume "${prefix}" "${game}" "${name}"
    done < <(maps_list_host "${host}")
    printf '%s\n' "Environment=MAPS_LOCAL=/maps-local"
    printf '%s\n' "# maps-local: end"
}

maps_install_unit() {
    local file=$1 fastdl=${2:-0} block tmp
    [[ -f "${file}" ]] || maps_die "no unit file ${file}" || return 1
    block=$(maps_quadlet_block "${fastdl}") || return 1
    tmp=$(mktemp)
    local blockfile
    blockfile=$(mktemp)
    printf '%s\n' "${block}" > "${blockfile}"
    # shellcheck disable=SC2329 # awk calls this by name
    if grep -q '# maps-local: begin' "${file}"; then
        awk -v blockfile="${blockfile}" '
            $0 == "# maps-local: begin" {
                while ((getline line < blockfile) > 0) print line
                close(blockfile)
                skip = 1
                next
            }
            skip && $0 == "# maps-local: end" { skip = 0; next }
            skip { next }
            { print }
        ' "${file}" > "${tmp}"
    elif [[ "${fastdl}" -eq 0 ]] && grep -q ':/hlds/state' "${file}"; then
        awk -v blockfile="${blockfile}" '
            !done && $0 ~ /Volume=.*:\/hlds\/state/ {
                while ((getline line < blockfile) > 0) print line
                close(blockfile)
                done = 1
            }
            { print }
        ' "${file}" > "${tmp}"
    elif grep -qx 'ReadOnly=true' "${file}"; then
        awk -v blockfile="${blockfile}" '
            !done && $0 == "ReadOnly=true" {
                while ((getline line < blockfile) > 0) print line
                close(blockfile)
                done = 1
            }
            { print }
        ' "${file}" > "${tmp}"
    else
        rm -f "${tmp}" "${blockfile}"
        rm -f "${tmp}"
        maps_die "${file} has no place to put the maps-local block (wanted Volume=...:/hlds/state or ReadOnly=true)" || return 1
    fi
    rm -f "${blockfile}"
    if cmp -s "${file}" "${tmp}"; then
        rm -f "${tmp}"
        echo "[maps] ${file} already has the maps-local block"
        return 0
    fi
    mv "${tmp}" "${file}"
    echo "[maps] updated ${file}"
}

maps_main() {
    local cmd=${1:-} fastdl=0 host="" game=cstrike prefix="${MAPS_UNIT_PREFIX}"
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --fastdl) fastdl=1; shift ;;
            --host)
                host=${2:?--host needs a directory}
                shift 2
                ;;
            --game)
                game=${2:?--game needs a name}
                shift 2
                ;;
            --prefix)
                prefix=${2:?--prefix needs a path}
                shift 2
                ;;
            *)
                if [[ "${cmd}" == "install-unit" && -z "${host}" && "$1" != --* ]]; then
                    host=$1
                    shift
                else
                    echo "usage: ${0##*/} quadlet-block [--fastdl] | volumes --host DIR [--game NAME] [--prefix PATH] | install-unit FILE [--fastdl] | apply | stage" >&2
                    return 2
                fi
                ;;
        esac
    done
    case "${cmd}" in
        quadlet-block) maps_quadlet_block "${fastdl}" ;;
        volumes)
            [[ -n "${host}" ]] || maps_die "volumes needs --host" || return 1
            GAME=${game} maps_volume_block "${host}" "${game}" "${prefix}"
            ;;
        install-unit)
            [[ -n "${host}" ]] || maps_die "install-unit needs a unit file" || return 1
            maps_install_unit "${host}" "${fastdl}"
            ;;
        apply) maps_apply_game ;;
        stage) maps_stage_fastdl ;;
        *)
            echo "usage: ${0##*/} quadlet-block [--fastdl] | volumes --host DIR [--game NAME] [--prefix PATH] | install-unit FILE [--fastdl] | apply | stage" >&2
            return 2
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    maps_main "$@"
fi
