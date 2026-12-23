#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Host maps (~/cs-maps): the game container links or requires a file mount,
# and FastDL publishes a host file only when the manifest says fastdl=yes.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

SCRIPT="${ROOT}/scripts/overlay-host-maps.sh"
WORK=$(mktemp -d)
trap 'chmod -R u+w "${WORK}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT

run_maps() {
    set +e
    env "$@" bash "${SCRIPT}" "${CMD[@]}" >"${WORK}/out" 2>"${WORK}/err"
    status=$?
    set -e
    err=$(cat "${WORK}/err")
}

# --- Quadlet block matches the committed movement units --------------------
block=$(bash "${SCRIPT}" quadlet-block)
fastdl_block=$(bash "${SCRIPT}" quadlet-block --fastdl)
game_unit=$(cat "${ROOT}/quadlet/cs-server-movement.container")
fastdl_unit=$(cat "${ROOT}/quadlet/cs-fastdl-movement.container")
assert_contains "game unit contains the generated block" "${game_unit}" "${block}"
assert_contains "FastDL unit contains the directory mount only" "${fastdl_unit}" "${fastdl_block}"
assert_not_contains "FastDL block has no bsp file mount" "${fastdl_block}" ".bsp:"

# Re-applying the block does not change the committed units.
cp "${ROOT}/quadlet/cs-server-movement.container" "${WORK}/game.container"
cp "${ROOT}/quadlet/cs-fastdl-movement.container" "${WORK}/fastdl.container"
bash "${SCRIPT}" install-unit "${WORK}/game.container" >/dev/null
bash "${SCRIPT}" install-unit --fastdl "${WORK}/fastdl.container" >/dev/null
cmp -s "${ROOT}/quadlet/cs-server-movement.container" "${WORK}/game.container" ||
    fail "install-unit changed the committed game unit"
cmp -s "${ROOT}/quadlet/cs-fastdl-movement.container" "${WORK}/fastdl.container" ||
    fail "install-unit changed the committed FastDL unit"

printf '[Container]\nReadOnly=false\n' > "${WORK}/no-anchor.container"
if bash "${SCRIPT}" install-unit --fastdl "${WORK}/no-anchor.container" >"${WORK}/no-anchor.log" 2>&1; then
    fail "install-unit reported success without an insertion point"
fi
assert_contains "missing insertion point is diagnosed" "$(cat "${WORK}/no-anchor.log")" "no place to put"

# A unit that predates the block gains it in front of the state volume,
# and Image= is left alone.
cat > "${WORK}/old.container" <<'EOF'
[Container]
Image=ghcr.io/kevintcoughlin/cs-server-movement:sha-old@sha256:abc
Volume=%h/.config/cs-server-movement/modes:/hlds/cstrike/modes:ro,Z
Volume=cs-server-state-movement:/hlds/state
Environment=FASTDL_URL=http://203.0.113.5:27080/cstrike/
EOF
bash "${SCRIPT}" install-unit "${WORK}/old.container" >/dev/null
updated=$(cat "${WORK}/old.container")
assert_contains "install-unit keeps the digest pin" "${updated}" "sha-old@sha256:abc"
assert_contains "install-unit keeps FASTDL_URL" "${updated}" "http://203.0.113.5:27080/cstrike/"
assert_contains "install-unit adds the host tree" "${updated}" "Volume=%h/cs-maps:/maps-local:ro,Z"
assert_contains "install-unit adds a rotation bsp" "${updated}" \
    "Volume=%h/cs-maps/maps/bkz_goldbhop.bsp:/hlds/cstrike/maps/bkz_goldbhop.bsp:ro,Z"
# The block sits before the state volume.
state_at=$(grep -n 'Volume=cs-server-state-movement:/hlds/state' "${WORK}/old.container" | cut -d: -f1)
maps_at=$(grep -n 'Volume=%h/cs-maps:/maps-local:ro,Z' "${WORK}/old.container" | cut -d: -f1)
[[ "${maps_at}" -lt "${state_at}" ]] || fail "maps-local block should precede the state volume"

# --- apply: link when writable, never hide, fail when missing ---------------
CMD=(apply)
run_maps MAPS_LOCAL="${WORK}/missing"
[[ "${status}" -ne 0 ]] || fail "missing MAPS_LOCAL should fail"
assert_contains "missing directory is named" "${err}" "is not a directory"
assert_contains "missing directory names the populate command" "${err}" "just fetch-maps-host"

mkdir -p "${WORK}/empty"
run_maps MAPS_LOCAL="${WORK}/empty"
[[ "${status}" -ne 0 ]] || fail "empty host dir should fail"
assert_contains "empty host dir asks for a populate" "${err}" "no .bsp"

mkdir -p "${WORK}/hlds/cstrike/maps" "${WORK}/host/maps" "${WORK}/host/sound"
printf 'baked\n' > "${WORK}/hlds/cstrike/maps/kz_baked.bsp"
printf 'hostbaked\n' > "${WORK}/host/maps/kz_baked.bsp"
printf 'new\n' > "${WORK}/host/maps/kz_fromhost.bsp"
printf 'wav\n' > "${WORK}/host/sound/horn.wav"
(
    cd "${WORK}/hlds"
    MAPS_LOCAL="${WORK}/host" GAME=cstrike bash "${SCRIPT}" apply
) >"${WORK}/apply.out" 2>"${WORK}/apply.err"
[[ -L "${WORK}/hlds/cstrike/maps/kz_fromhost.bsp" ]] || fail "host bsp was not linked"
[[ -L "${WORK}/hlds/cstrike/sound/horn.wav" ]] || fail "host sound was not linked"
[[ "$(cat "${WORK}/hlds/cstrike/maps/kz_baked.bsp")" == "baked" ]] ||
    fail "existing map was replaced by the host file"
assert_contains "apply reports the host maps" "$(cat "${WORK}/apply.out")" "2 host map"

mkdir -p "${WORK}/stock/maps"
printf 'x\n' > "${WORK}/stock/maps/de_dust2.bsp"
run_maps MAPS_LOCAL="${WORK}/stock"
# apply walks from the cwd's game dir. Run it in a tree.
set +e
stock_err=$(
    cd "${WORK}/hlds"
    MAPS_LOCAL="${WORK}/stock" GAME=cstrike bash "${SCRIPT}" apply 2>&1
)
stock_status=$?
set -e
[[ "${stock_status}" -ne 0 ]] || fail "a stock map name should be refused: ${stock_err}"
assert_contains "stock map refusal" "${stock_err}" "must not hide"

mkdir -p "${WORK}/escape/maps"
printf 'x\n' > "${WORK}/escape/maps/ok.bsp"
ln -s /etc/passwd "${WORK}/escape/maps/escaped.bsp" 2>/dev/null || true
# A path with .. is refused when find reports it. A symlink that leaves the
# tree is dropped, so the bsp that stays is still applied.
(
    cd "${WORK}/hlds"
    MAPS_LOCAL="${WORK}/escape" GAME=cstrike bash "${SCRIPT}" apply
) >/dev/null
if [[ -e "${WORK}/hlds/cstrike/maps/escaped.bsp" ]]; then
    target=$(readlink "${WORK}/hlds/cstrike/maps/escaped.bsp" || true)
    case "${target}" in
        /etc/passwd | */etc/passwd) fail "a symlink out of the host tree was linked" ;;
    esac
fi

# --- FastDL stage: fastdl=no stays out, fastdl=yes is added ------------------
mkdir -p "${WORK}/image/cstrike/maps" "${WORK}/image/cstrike"
printf 'stock\n' > "${WORK}/image/cstrike/maps/scoutzknivez.bsp"
printf 'wad\n' > "${WORK}/image/cstrike/cstrike.wad"
mkdir -p "${WORK}/pub/maps" "${WORK}/pub/sound"
printf 'climb\n' > "${WORK}/pub/maps/kz_man_everest.bsp"
printf 'surf\n' > "${WORK}/pub/maps/surf_ski_5.bsp"
printf 'yes\n' > "${WORK}/pub/maps/cleared_one.bsp"
printf 'secret\n' > "${WORK}/pub/sound/secret.wav"
printf "host\n" > "${WORK}/pub/cstrike.wad"
printf 'public\n' > "${WORK}/pub/sound/public.wav"
printf '%s\n' \
    $'cleared_one\thttps://example.invalid/c\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\ttest\ttest\tsound/public.wav,cstrike.wad\tyes' \
    $'kz_man_everest\thttps://example.invalid/k\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\ttest\ttest\tsound/secret.wav\tno' \
    > "${WORK}/manifest.tsv"

mkdir -p "${WORK}/stage" "${WORK}/real-stage"
stage=$(
    MAPS_LOCAL="${WORK}/pub" \
        MAPS_MANIFEST="${WORK}/manifest.tsv" \
        HLDS_ROOT="${WORK}/image" \
        MAPS_STAGE_ROOT="${WORK}/stage/fastdl-root" \
        GAME=cstrike \
        bash "${SCRIPT}" stage 2>"${WORK}/stage.err"
)
[[ "${stage}" == "${WORK}/stage/fastdl-root" ]] || fail "stage root: ${stage}"
[[ -f "${stage}/cstrike/maps/scoutzknivez.bsp" ]] || fail "baked map missing from the serve tree"
[[ -f "${stage}/cstrike/cstrike.wad" ]] || fail "baked wad missing from the serve tree"
[[ $(cat "${stage}/cstrike/cstrike.wad") == wad ]] || fail "host wad replaced the baked wad"
[[ -f "${stage}/cstrike/maps/cleared_one.bsp" ]] || fail "fastdl=yes host map was not served"
[[ -f "${stage}/cstrike/sound/public.wav" ]] || fail "extra of a cleared map was not served"
[[ ! -e "${stage}/cstrike/maps/kz_man_everest.bsp" ]] || fail "fastdl=no climb map was served"
[[ ! -e "${stage}/cstrike/maps/surf_ski_5.bsp" ]] || fail "a map the manifest does not clear was served"
[[ ! -e "${stage}/cstrike/sound/secret.wav" ]] || fail "extra of a fastdl=no map was served"
assert_contains "climb map is named in the log" "$(cat "${WORK}/stage.err")" "not serving kz_man_everest (fastdl=no)"

# The real manifest keeps the four climb maps off FastDL.
mkdir -p "${WORK}/real/maps"
for map in kz_man_everest bkz_goldbhop bkz_toonworld kz_climbers_b01 surf_ski_5; do
    printf 'x\n' > "${WORK}/real/maps/${map}.bsp"
done
real_stage=$(
    MAPS_LOCAL="${WORK}/real" \
        MAPS_MANIFEST="${ROOT}/maps/manifest.tsv" \
        HLDS_ROOT="${WORK}/image" \
        MAPS_STAGE_ROOT="${WORK}/real-stage/fastdl-root" \
        GAME=cstrike \
        bash "${SCRIPT}" stage 2>"${WORK}/real.err"
)
for map in kz_man_everest bkz_goldbhop bkz_toonworld kz_climbers_b01 surf_ski_5; do
    [[ ! -e "${real_stage}/cstrike/maps/${map}.bsp" ]] || fail "real manifest served ${map}"
done
assert_contains "real manifest logs the climb map" "$(cat "${WORK}/real.err")" "not serving bkz_toonworld (fastdl=no)"

# volumes refuses a stock name and emits a file mount for a custom one.
set +e
vol=$(bash "${SCRIPT}" volumes --host "${WORK}/stock" --prefix '%h/cs-maps' 2>&1)
vol_status=$?
set -e
[[ "${vol_status}" -ne 0 ]] || fail "volumes should refuse de_dust2: ${vol}"
assert_contains "volumes names the stock map" "${vol}" "must not hide"
vol=$(bash "${SCRIPT}" volumes --host "${WORK}/host" --game cstrike --prefix '%h/cs-maps')
assert_contains "volumes mounts the custom bsp" "${vol}" \
    "Volume=%h/cs-maps/maps/kz_fromhost.bsp:/hlds/cstrike/maps/kz_fromhost.bsp:ro,Z"
assert_contains "volumes mounts the sound" "${vol}" \
    "Volume=%h/cs-maps/sound/horn.wav:/hlds/cstrike/sound/horn.wav:ro,Z"
assert_contains "volumes mounts a writable nav" "${vol}" \
    "Volume=%h/cs-maps/nav/kz_fromhost.nav:/hlds/cstrike/maps/kz_fromhost.nav:Z"
[[ -f "${WORK}/host/nav/kz_fromhost.nav" ]] || fail "volumes did not create the nav file"
assert_not_contains "writable nav is not read-only" "${vol}" \
    "nav/kz_fromhost.nav:/hlds/cstrike/maps/kz_fromhost.nav:ro"

# A model and a gfx/env sky are mounted like a sound. FastDL serves one only
# when its row is fastdl=yes.
mkdir -p "${WORK}/assets/maps" "${WORK}/assets/models/xmasblock" "${WORK}/assets/gfx/env"
printf 'yes\n' > "${WORK}/assets/maps/cleared_one.bsp"
printf 'mdl\n' > "${WORK}/assets/models/xmasblock/lekstok.mdl"
printf 'tga\n' > "${WORK}/assets/gfx/env/arcnbk.tga"
printf '%s\n' \
    $'cleared_one\thttps://example.invalid/c\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\ttest\ttest\tmodels/xmasblock/lekstok.mdl\tyes' \
    $'de_dust2_xmas\thttps://example.invalid/d\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\ttest\ttest\tgfx/env/arcnbk.tga\tno' \
    > "${WORK}/assets-manifest.tsv"
asset_vol=$(bash "${SCRIPT}" volumes --host "${WORK}/assets" --game cstrike --prefix '%h/cs-maps')
assert_contains "volumes mounts the model" "${asset_vol}" \
    "Volume=%h/cs-maps/models/xmasblock/lekstok.mdl:/hlds/cstrike/models/xmasblock/lekstok.mdl:ro,Z"
assert_contains "volumes mounts the sky" "${asset_vol}" \
    "Volume=%h/cs-maps/gfx/env/arcnbk.tga:/hlds/cstrike/gfx/env/arcnbk.tga:ro,Z"
mkdir -p "${WORK}/asset-stage"
asset_stage=$(
    MAPS_LOCAL="${WORK}/assets" \
        MAPS_MANIFEST="${WORK}/assets-manifest.tsv" \
        HLDS_ROOT="${WORK}/image" \
        MAPS_STAGE_ROOT="${WORK}/asset-stage/fastdl-root" \
        GAME=cstrike \
        bash "${SCRIPT}" stage 2>"${WORK}/asset-stage.err"
)
[[ -f "${asset_stage}/cstrike/models/xmasblock/lekstok.mdl" ]] || fail "fastdl=yes model was not served"
[[ ! -e "${asset_stage}/cstrike/gfx/env/arcnbk.tga" ]] || fail "fastdl=no sky was served"
assert_contains "fastdl=no sky is named in the log" "$(cat "${WORK}/asset-stage.err")" \
    "not serving gfx/env/arcnbk.tga"

# hostdl=yes is this server's download URL. fastdl stays no, so the same
# files stay out of a published image. A climb map and a file the row does
# not list stay off the sidecar.
mkdir -p "${WORK}/xmas/maps" "${WORK}/xmas/sound/xmasblock" \
    "${WORK}/xmas/models/xmasblock" "${WORK}/xmas/gfx/env" "${WORK}/xmas-stage"
printf 'bsp\n' > "${WORK}/xmas/maps/de_dust2_xmas.bsp"
printf 'res\n' > "${WORK}/xmas/maps/de_dust2_xmas.res"
printf 'wav\n' > "${WORK}/xmas/sound/xmasblock/coolwind2.wav"
printf 'mdl\n' > "${WORK}/xmas/models/xmasblock/lekstok.mdl"
printf 'tga\n' > "${WORK}/xmas/gfx/env/arcnbk.tga"
printf 'climb\n' > "${WORK}/xmas/maps/kz_man_everest.bsp"
printf 'stray\n' > "${WORK}/xmas/sound/stray.wav"
xmas_stage=$(
    MAPS_LOCAL="${WORK}/xmas" \
        MAPS_MANIFEST="${ROOT}/maps/manifest.tsv" \
        HLDS_ROOT="${WORK}/image" \
        MAPS_STAGE_ROOT="${WORK}/xmas-stage/fastdl-root" \
        GAME=cstrike \
        bash "${SCRIPT}" stage 2>"${WORK}/xmas-stage.err"
)
[[ -f "${xmas_stage}/cstrike/maps/de_dust2_xmas.bsp" ]] || fail "hostdl map bsp was not served"
[[ -f "${xmas_stage}/cstrike/maps/de_dust2_xmas.res" ]] || fail "hostdl map res was not served"
[[ -f "${xmas_stage}/cstrike/sound/xmasblock/coolwind2.wav" ]] || fail "hostdl sound was not served"
[[ -f "${xmas_stage}/cstrike/models/xmasblock/lekstok.mdl" ]] || fail "hostdl model was not served"
[[ -f "${xmas_stage}/cstrike/gfx/env/arcnbk.tga" ]] || fail "hostdl sky was not served"
[[ ! -e "${xmas_stage}/cstrike/maps/kz_man_everest.bsp" ]] || fail "hostdl served a fastdl=no climb map"
[[ ! -e "${xmas_stage}/cstrike/sound/stray.wav" ]] || fail "hostdl served a file the row does not list"
assert_contains "climb map stays off the sidecar" "$(cat "${WORK}/xmas-stage.err")" \
    "not serving kz_man_everest (fastdl=no)"

# A read-only game dir, the way the container root is. Files for a map this
# server does not play are a warning. A file its mapcycle uses still exits 1.
ro_tree() {
    local root=$1
    mkdir -p "${root}/cstrike/maps" "${root}/host/maps" "${root}/host/gfx/env" \
        "${root}/host/models/xmasblock" "${root}/host/sound/xmasblock"
    printf 'bsp\n' > "${root}/host/maps/kz_fromhost.bsp"
    printf 'xmas\n' > "${root}/host/maps/de_dust2_xmas.bsp"
    printf 'res\n' > "${root}/host/maps/de_dust2_xmas.res"
    printf 'tga\n' > "${root}/host/gfx/env/arcnbk.tga"
    printf 'mdl\n' > "${root}/host/models/xmasblock/lekstok.mdl"
    printf 'wav\n' > "${root}/host/sound/xmasblock/coolwind2.wav"
    printf 'kz_fromhost\n' > "${root}/cstrike/mapcycle-movement.txt"
    printf 'de_dust2_xmas\n' > "${root}/cstrike/mapcycle-dust2-xmas.txt"
}

ro_lock() {
    chmod a-w "$1/cstrike" "$1/cstrike/maps"
}

ro_apply() {
    local root=$1
    shift
    set +e
    (
        cd "${root}"
        env -u MODE -u MAP "$@" \
            MAPS_MANIFEST="${ROOT}/maps/manifest.tsv" \
            GAME=cstrike \
            bash "${SCRIPT}" apply
    ) >"${WORK}/ro.out" 2>"${WORK}/ro.err"
    ro_status=$?
    set -e
    ro_err=$(cat "${WORK}/ro.err")
    ro_out=$(cat "${WORK}/ro.out")
}

ro_tree "${WORK}/ro-miss"
ro_lock "${WORK}/ro-miss"
ro_apply "${WORK}/ro-miss" MAPCYCLE=mapcycle-movement.txt MAPS_LOCAL="${WORK}/ro-miss/host"
[[ "${ro_status}" -ne 0 ]] || fail "an unmounted rotation bsp should fail: ${ro_err}"
assert_contains "missing rotation bsp is fatal" "${ro_err}" "is not visible"
assert_contains "missing rotation bsp names the file" "${ro_err}" "maps/kz_fromhost.bsp"
assert_contains "christmas sky is not fatal on the movement cycle" "${ro_err}" \
    "skipping gfx/env/arcnbk.tga: not part of this server's mapcycle (mapcycle-movement.txt)"
assert_contains "christmas bsp is not fatal on the movement cycle" "${ro_err}" \
    "skipping maps/de_dust2_xmas.bsp"
assert_not_contains "the skipped sky is not described as a missing mount" "${ro_err}" \
    "gfx/env/arcnbk.tga is not visible"

ro_tree "${WORK}/ro-ok"
printf 'mounted\n' > "${WORK}/ro-ok/cstrike/maps/kz_fromhost.bsp"
ro_lock "${WORK}/ro-ok"
ro_apply "${WORK}/ro-ok" MAPCYCLE=mapcycle-movement.txt MAPS_LOCAL="${WORK}/ro-ok/host"
[[ "${ro_status}" -eq 0 ]] || fail "mounted rotation bsp should allow other files: ${ro_err}"
assert_contains "summary counts the skipped files" "${ro_out}" "skipped"
assert_contains "christmas sound is skipped" "${ro_err}" "skipping sound/xmasblock/coolwind2.wav"
assert_contains "christmas model is skipped" "${ro_err}" "skipping models/xmasblock/lekstok.mdl"
[[ ! -e "${WORK}/ro-ok/cstrike/gfx/env/arcnbk.tga" ]] || fail "a skipped file was linked on a read-only tree"

ro_tree "${WORK}/ro-xmas"
printf 'mounted\n' > "${WORK}/ro-xmas/cstrike/maps/de_dust2_xmas.bsp"
printf 'mounted\n' > "${WORK}/ro-xmas/cstrike/maps/de_dust2_xmas.res"
mkdir -p "${WORK}/ro-xmas/cstrike/gfx/env" "${WORK}/ro-xmas/cstrike/models/xmasblock"
printf 'mounted\n' > "${WORK}/ro-xmas/cstrike/gfx/env/arcnbk.tga"
printf 'mounted\n' > "${WORK}/ro-xmas/cstrike/models/xmasblock/lekstok.mdl"
ro_lock "${WORK}/ro-xmas"
ro_apply "${WORK}/ro-xmas" MAPCYCLE=mapcycle-dust2-xmas.txt MAP=de_dust2_xmas \
    MAPS_LOCAL="${WORK}/ro-xmas/host"
[[ "${ro_status}" -ne 0 ]] || fail "an unmounted manifest extra should fail: ${ro_err}"
assert_contains "christmas sound is required on its own cycle" "${ro_err}" \
    "sound/xmasblock/coolwind2.wav is not visible"
assert_contains "movement bsp is not required on the christmas cycle" "${ro_err}" \
    "skipping maps/kz_fromhost.bsp: not part of this server's mapcycle (mapcycle-dust2-xmas.txt)"

ro_tree "${WORK}/ro-legacy"
ro_lock "${WORK}/ro-legacy"
ro_apply "${WORK}/ro-legacy" MAPS_LOCAL="${WORK}/ro-legacy/host"
[[ "${ro_status}" -ne 0 ]] || fail "with no mapcycle, an unmounted file should still fail: ${ro_err}"
assert_contains "legacy check still asks for a mount" "${ro_err}" "is not visible"
assert_not_contains "legacy check does not skip host files" "${ro_err}" \
    "not part of this server's mapcycle"

# shellcheck disable=SC1090
source "${SCRIPT}"
if ! MAPCYCLE=mapcycle-movement.txt GAME=cstrike maps_unit_scope; then
    fail "movement mapcycle should scope"
fi
if maps_rel_required "maps/kz_man_everest.bsp"; then
    :
else
    fail "kz_man_everest.bsp should be required for the movement cycle"
fi
if maps_rel_required "gfx/env/arcnbk.tga"; then
    fail "arcnbk.tga should not be required for the movement cycle"
fi
if maps_rel_required "maps/de_dust2_xmas.bsp"; then
    fail "de_dust2_xmas.bsp should not be required for the movement cycle"
fi
if ! MAPCYCLE=mapcycle-dust2-xmas.txt GAME=cstrike maps_unit_scope; then
    fail "christmas mapcycle should scope"
fi
if maps_rel_required "gfx/env/arcnbk.tga"; then
    :
else
    fail "arcnbk.tga should be required for the christmas cycle"
fi
if maps_rel_required "sound/xmasblock/coolwind2.wav"; then
    :
else
    fail "coolwind2.wav should be required for the christmas cycle"
fi

printf 'maps local tests passed\n'
