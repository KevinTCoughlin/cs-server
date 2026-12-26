#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# The redistribution allowlist is scripts/cleared-maps.sh (manifest rows
# with fastdl=yes). Published images and FastDL both use it. The four climb
# maps from v1.5.0 stay off it, and the v1.5.0 surf and climb rotations
# still name the maps those modes play.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

# Every manifest row is cleared or not, and the two lists do not overlap.
cleared=$(bash "${ROOT}/scripts/cleared-maps.sh")
uncleared=$(bash "${ROOT}/scripts/cleared-maps.sh" --uncleared)
[[ -z "${cleared}" ]] || fail "the current manifest clears a map; this test expects none"
[[ -n "${uncleared}" ]] || fail "the manifest has no pinned maps"

while IFS= read -r row || [[ -n "${row}" ]]; do
    IFS=$'\037' read -r name _url _sum _license _attribution _extras fastdl _hostdl <<< "${row//$'\t'/$'\037'}"
    [[ -z "${name}" || "${name}" == \#* ]] && continue
    if [[ "${fastdl:-no}" == yes ]]; then
        grep -Fxq "${name}" <<< "${cleared}" || fail "${name} is fastdl=yes but not on the allowlist"
        if grep -Fxq "${name}" <<< "${uncleared}"; then
            fail "${name} is on both lists"
        fi
    else
        grep -Fxq "${name}" <<< "${uncleared}" || fail "${name} is not cleared but missing from --uncleared"
        if grep -Fxq "${name}" <<< "${cleared}"; then
            fail "${name} is not fastdl=yes but the allowlist includes it"
        fi
    fi
done < "${ROOT}/maps/manifest.tsv"

# v1.5.0 climb and surf. The modes still name these maps. None is cleared,
# so a published image must not contain them.
climb_v150=(kz_man_everest bkz_goldbhop bkz_toonworld kz_climbers_b01)
surf_v150=(surf_ski_5 surf_nice_fly_4 surf_srventer surf_nice_fly surf_colorama_beta)
for name in "${climb_v150[@]}"; do
    grep -Fxq "${name}" "${ROOT}/config/mapcycle-climb.txt" || fail "climb rotation lost ${name}"
    grep -Fxq "${name}" "${ROOT}/config/mapcycle-movement.txt" || fail "movement rotation lost ${name}"
    grep -Fxq "${name}" <<< "${uncleared}" || fail "${name} must stay off the allowlist until it is cleared"
done
for name in "${surf_v150[@]}"; do
    grep -Fxq "${name}" "${ROOT}/config/mapcycle-surf.txt" || fail "surf rotation lost ${name}"
    grep -Fxq "${name}" "${ROOT}/config/mapcycle-movement.txt" || fail "movement rotation lost ${name}"
    grep -Fxq "${name}" <<< "${uncleared}" || fail "${name} must stay off the allowlist until it is cleared"
done

# The real tree publishes none of them.
bash "${ROOT}/scripts/check-published-maps.sh" "${ROOT}/maps" "${ROOT}/docs/cstrike/maps" >/dev/null

# A directory that contains one of the four fails. Stock and first-party
# names in the same directory do not.
bad="${WORK}/context"
mkdir -p "${bad}"
printf 'x' > "${bad}/de_dust2.bsp"
printf 'x' > "${bad}/scoutzknivez.bsp"
printf 'x' > "${bad}/scoutzknivez.nav"
printf 'x' > "${bad}/kz_man_everest.bsp"
printf 'x' > "${bad}/bkz_goldbhop.nav"
printf 'x' > "${bad}/surf_ski_5.bsp.bz2"
printf 'x' > "${bad}/de_vegas.wad"
printf 'x' > "${bad}/cs_assault.wad"
set +e
output=$(bash "${ROOT}/scripts/check-published-maps.sh" "${bad}" 2>&1)
status=$?
set -e
[[ "${status}" -eq 1 ]] || fail "uncleared maps in the context were accepted (status ${status})"
assert_contains "the allowlist is part of the report" "${output}" "allowlist:"
assert_contains "an empty allowlist is shown" "${output}" "(none)"
assert_contains "the context map list includes a stock map" "${output}" "de_dust2"
assert_contains "the context map list includes a surf map that is present" "${output}" "surf_ski_5"
for name in kz_man_everest.bsp bkz_goldbhop.nav surf_ski_5.bsp.bz2 de_vegas.wad; do
    assert_contains "${name} is rejected" "${output}" "${name}: not on the redistribution allowlist"
done
assert_not_contains "stock maps are not rejected" "${output}" "de_dust2.bsp: not on the redistribution allowlist"
assert_not_contains "a stock wad is not an uncleared extra" "${output}" "cs_assault.wad: not on the redistribution allowlist"
assert_not_contains "first-party maps are not rejected" "${output}" "scoutzknivez.bsp: not on the redistribution allowlist"

# Every uncleared pinned map is rejected on its own, not only the four.
while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    one="${WORK}/one"
    rm -rf "${one}"
    mkdir -p "${one}"
    printf 'x' > "${one}/${name}.bsp"
    if bash "${ROOT}/scripts/check-published-maps.sh" "${one}" >/dev/null 2>&1; then
        fail "${name}.bsp was accepted and it is not cleared"
    fi
done <<< "${uncleared}"

# Published copy: the four and the surf maps stay out. A bundled nav stays.
src="${WORK}/src"
dest="${WORK}/dest"
mkdir -p "${src}" "${dest}"
printf 'stock' > "${dest}/de_dust2.bsp"
printf 'nav' > "${src}/scoutzknivez.nav"
printf 'keep' > "${src}/.gitkeep"
for name in "${climb_v150[@]}" "${surf_v150[@]}"; do
    printf 'x' > "${src}/${name}.bsp"
done
MAP_POLICY=cleared bash "${ROOT}/scripts/install-maps.sh" "${src}" "${dest}" >/dev/null
for name in "${climb_v150[@]}" "${surf_v150[@]}"; do
    [[ ! -e "${dest}/${name}.bsp" ]] || fail "cleared install copied ${name}.bsp"
done
[[ -f "${dest}/de_dust2.bsp" ]] || fail "cleared install removed the stock map"
[[ -f "${dest}/scoutzknivez.nav" ]] || fail "cleared install dropped the bundled nav"
[[ -f "${dest}/.gitkeep" ]] || fail "cleared install dropped .gitkeep"

# A row marked yes is copied. That is the allowlist, not a denylist of the
# four climb names.
printf 'yes-map\thttps://example.invalid/y\tabc\tCC0\tauthor\t-\tyes\n' > "${WORK}/manifest.tsv"
printf 'no-map\thttps://example.invalid/n\tdef\tunknown-no-fastdl\tauthor\t-\tno\n' >> "${WORK}/manifest.tsv"
allow_src="${WORK}/allow-src"
allow_dest="${WORK}/allow-dest"
mkdir -p "${allow_src}" "${allow_dest}"
printf 'stock' > "${allow_dest}/de_dust2.bsp"
printf 'y' > "${allow_src}/yes-map.bsp"
printf 'n' > "${allow_src}/no-map.bsp"
MAP_POLICY=cleared MAPS_MANIFEST="${WORK}/manifest.tsv" \
    bash "${ROOT}/scripts/install-maps.sh" "${allow_src}" "${allow_dest}" >/dev/null
[[ -f "${allow_dest}/yes-map.bsp" ]] || fail "cleared install dropped the one allowlisted map"
[[ ! -e "${allow_dest}/no-map.bsp" ]] || fail "cleared install copied a map that is not on the allowlist"

# Private build: the modes' maps are in the image the operator builds.
priv="${WORK}/private"
mkdir -p "${priv}"
printf 'stock' > "${priv}/de_dust2.bsp"
MAP_POLICY=local bash "${ROOT}/scripts/install-maps.sh" "${src}" "${priv}" >/dev/null
for name in "${climb_v150[@]}" "${surf_v150[@]}"; do
    [[ -f "${priv}/${name}.bsp" ]] || fail "local install left out ${name}, which the mode still plays"
done
[[ -f "${priv}/scoutzknivez.nav" ]] || fail "local install left out the bundled nav"

# A wad next to an uncleared map stays out of a published copy and is copied
# into the game directory (the parent of the maps dir) for a private one.
wad_src="${WORK}/wad-src"
wad_maps="${WORK}/wad-game/maps"
mkdir -p "${wad_src}/wads" "${wad_maps}"
printf 'WAD3' > "${wad_src}/wads/de_vegas.wad"
printf 'stock-wad' > "${WORK}/wad-game/cs_assault.wad"
printf 'bsp' > "${wad_src}/fy_iceworld.bsp"
MAP_POLICY=cleared bash "${ROOT}/scripts/install-maps.sh" "${wad_src}" "${wad_maps}" >/dev/null
[[ ! -e "${WORK}/wad-game/de_vegas.wad" ]] || fail "cleared install copied de_vegas.wad"
[[ ! -e "${wad_maps}/fy_iceworld.bsp" ]] || fail "cleared install copied fy_iceworld.bsp"
[[ -f "${WORK}/wad-game/cs_assault.wad" ]] || fail "cleared install removed the stock wad"
priv_wad="${WORK}/wad-private/maps"
mkdir -p "${priv_wad}"
MAP_POLICY=local bash "${ROOT}/scripts/install-maps.sh" "${wad_src}" "${priv_wad}" >/dev/null
[[ -f "${WORK}/wad-private/de_vegas.wad" ]] || fail "local install left de_vegas.wad out of the game directory"
[[ -f "${priv_wad}/fy_iceworld.bsp" ]] || fail "local install left out fy_iceworld.bsp"
cmp -s "${wad_src}/wads/de_vegas.wad" "${WORK}/wad-private/de_vegas.wad" || fail "local install changed the wad"

# --from-image reads the game maps and the FastDL link. A stub engine prints
# the listing a built image would.
stub="${WORK}/engine"
cat > "${stub}" <<'EOF'
#!/bin/sh
cat <<'LIST'
# game maps
de_dust2.bsp
scoutzknivez.bsp
scoutzknivez.nav
kz_man_everest.bsp
bkz_toonworld.bsp
# fastdl maps
de_dust2.bsp
scoutzknivez.bsp
kz_man_everest.bsp
surf_nice_fly.bsp
LIST
EOF
chmod +x "${stub}"
set +e
output=$(bash "${ROOT}/scripts/check-published-maps.sh" --from-image "${stub}" local/cs-server:movement 2>&1)
status=$?
set -e
[[ "${status}" -eq 1 ]] || fail "an image listing the four climb maps was accepted"
assert_contains "image game map list" "${output}" "de_dust2"
assert_contains "image game map list has the first-party map" "${output}" "scoutzknivez"
assert_contains "fastdl map list is separate" "${output}" $'fastdl maps:\n'
for name in kz_man_everest.bsp bkz_toonworld.bsp surf_nice_fly.bsp; do
    assert_contains "image rejected ${name}" "${output}" "${name}: not on the redistribution allowlist"
done

cat > "${stub}" <<'EOF'
#!/bin/sh
cat <<'LIST'
# game maps
de_dust2.bsp
scoutzknivez.bsp
# fastdl maps
de_dust2.bsp
scoutzknivez.bsp
# game wads
cs_assault.wad
halflife.wad
LIST
EOF
bash "${ROOT}/scripts/check-published-maps.sh" --from-image "${stub}" local/cs-server:ci >/dev/null

cat > "${stub}" <<'EOF'
#!/bin/sh
cat <<'LIST'
# game maps
de_dust2.bsp
# fastdl maps
de_dust2.bsp
# game wads
cs_assault.wad
de_vegas.wad
LIST
EOF
set +e
output=$(bash "${ROOT}/scripts/check-published-maps.sh" --from-image "${stub}" local/cs-server:ci 2>&1)
status=$?
set -e
[[ "${status}" -eq 1 ]] || fail "an image carrying de_vegas.wad was accepted"
assert_contains "uncleared wad in the image is rejected" "${output}" "de_vegas.wad: not on the redistribution allowlist"
assert_not_contains "stock wad in the image is kept" "${output}" "cs_assault.wad: not on the redistribution allowlist"

# A missing FastDL directory is an empty list, not a failure.
cat > "${stub}" <<'EOF'
#!/bin/sh
cat <<'LIST'
# game maps
de_dust2.bsp
# missing fastdl maps
LIST
EOF
output=$(bash "${ROOT}/scripts/check-published-maps.sh" --from-image "${stub}" local/cs-server:ci)
assert_contains "missing fastdl is reported empty" "${output}" $'fastdl maps:\n(none)'

# The publish workflows and the private build both name this policy.
move=$(cat "${ROOT}/.github/workflows/movement.yml")
docker_wf=$(cat "${ROOT}/.github/workflows/docker.yml")
nightly=$(cat "${ROOT}/.github/workflows/nightly.yml")
games=$(cat "${ROOT}/.github/workflows/games.yml")
for wf in "${move}" "${docker_wf}" "${nightly}"; do
    assert_contains "image workflow passes the cleared policy" "${wf}" "MAP_POLICY=cleared"
    assert_contains "image workflow checks the build context" "${wf}" "scripts/check-published-maps.sh maps docs/cstrike/maps"
    assert_contains "image workflow checks the built image" "${wf}" "scripts/check-published-maps.sh --from-image docker"
done
assert_contains "other game images check the build context" "${games}" "scripts/check-published-maps.sh maps docs/cstrike/maps"
assert_contains "movement fetch uses the allowlist" "${move}" "scripts/cleared-maps.sh"
assert_contains "FastDL recipe uses the allowlist" "$(cat "${ROOT}/justfile")" "scripts/cleared-maps.sh --uncleared"
assert_contains "compose private builds opt into local maps" "$(cat "${ROOT}/compose.yml")" "MAP_POLICY: \${MAP_POLICY:-local}"
assert_contains "Apple container private builds opt into local maps" "$(cat "${ROOT}/ops/cs-server")" "MAP_POLICY"

# Models and skies follow the wad rule: a published copy keeps a fastdl=no
# extra out, and a private copy puts a valid one in the game directory.
overlay_src="${WORK}/overlay-src"
overlay_maps="${WORK}/overlay-game/maps"
mkdir -p "${overlay_src}/models/xmasblock" "${overlay_src}/gfx/env" "${overlay_src}/gfx/other" "${overlay_maps}"
printf 'mdl' > "${overlay_src}/models/xmasblock/lekstok.mdl"
printf 'secret' > "${overlay_src}/models/xmasblock/secret.mdl"
printf 'spr' > "${overlay_src}/models/xmasblock/evil.spr"
printf 'tga' > "${overlay_src}/gfx/env/arcnbk.tga"
printf 'notes' > "${overlay_src}/gfx/env/notes.txt"
printf 'nope' > "${overlay_src}/gfx/other/nope.tga"
printf 'bsp' > "${overlay_src}/de_dust2_xmas.bsp"
printf '%s\n' \
    $'yes-map\thttps://example.invalid/y\tabc\tCC0\tauthor\tmodels/xmasblock/lekstok.mdl,gfx/env/arcnbk.tga\tyes' \
    $'de_dust2_xmas\thttps://example.invalid/n\tdef\tunknown-no-fastdl\tauthor\tmodels/xmasblock/secret.mdl\tno' \
    > "${WORK}/overlay-manifest.tsv"
overlay_out=$(MAP_POLICY=cleared MAPS_MANIFEST="${WORK}/overlay-manifest.tsv" \
    bash "${ROOT}/scripts/install-maps.sh" "${overlay_src}" "${overlay_maps}" 2>&1)
[[ -f "${WORK}/overlay-game/models/xmasblock/lekstok.mdl" ]] || fail "cleared install left out a fastdl=yes model"
[[ -f "${WORK}/overlay-game/gfx/env/arcnbk.tga" ]] || fail "cleared install left out a fastdl=yes sky"
[[ ! -e "${WORK}/overlay-game/models/xmasblock/secret.mdl" ]] || fail "cleared install copied a fastdl=no model"
[[ ! -e "${overlay_maps}/de_dust2_xmas.bsp" ]] || fail "cleared install copied de_dust2_xmas.bsp"
[[ ! -e "${WORK}/overlay-game/models/xmasblock/evil.spr" ]] || fail "cleared install copied a non-model"
[[ ! -e "${WORK}/overlay-game/gfx/env/notes.txt" ]] || fail "cleared install copied a non-sky"
[[ ! -e "${WORK}/overlay-game/gfx/other/nope.tga" ]] || fail "cleared install copied a sky outside gfx/env"
assert_contains "cleared install names the model it skipped" "${overlay_out}" "extra not cleared, left out: models/xmasblock/secret.mdl"
assert_eq "installed model is mode 644" "644" "$(mode_of "${WORK}/overlay-game/models/xmasblock/lekstok.mdl")"

overlay_priv="${WORK}/overlay-private/maps"
mkdir -p "${overlay_priv}"
MAP_POLICY=local bash "${ROOT}/scripts/install-maps.sh" "${overlay_src}" "${overlay_priv}" >/dev/null
[[ -f "${WORK}/overlay-private/models/xmasblock/lekstok.mdl" ]] || fail "local install left out lekstok.mdl"
[[ -f "${WORK}/overlay-private/models/xmasblock/secret.mdl" ]] || fail "local install left out a model that is not cleared"
[[ -f "${WORK}/overlay-private/gfx/env/arcnbk.tga" ]] || fail "local install left out the sky"
[[ -f "${overlay_priv}/de_dust2_xmas.bsp" ]] || fail "local install left out de_dust2_xmas.bsp"
[[ ! -e "${WORK}/overlay-private/models/xmasblock/evil.spr" ]] || fail "local install copied a non-model"
[[ ! -e "${WORK}/overlay-private/gfx/other/nope.tga" ]] || fail "local install copied a sky outside gfx/env"
cmp -s "${overlay_src}/models/xmasblock/lekstok.mdl" "${WORK}/overlay-private/models/xmasblock/lekstok.mdl" ||
    fail "local install changed the model"

# A file whose relative path contains '..' is refused before it is copied.
bad_src="${WORK}/bad-overlay"
bad_maps="${WORK}/bad-game/maps"
mkdir -p "${bad_src}/models/xmasblock" "${bad_maps}"
printf 'x' > "${bad_src}/models/xmasblock/foo..bar.mdl"
set +e
bad_out=$(MAP_POLICY=local bash "${ROOT}/scripts/install-maps.sh" "${bad_src}" "${bad_maps}" 2>&1)
bad_status=$?
set -e
[[ "${bad_status}" -ne 0 ]] || fail "a model path containing '..' was accepted"
assert_contains "model path containing '..' is refused" "${bad_out}" "refusing models/xmasblock/foo..bar.mdl"
[[ ! -e "${WORK}/bad-game/models/xmasblock/foo..bar.mdl" ]] || fail "refused model was copied"

# An image listing an uncleared model or sky is rejected. A stock name is not.
cat > "${stub}" <<'EOF'
#!/bin/sh
cat <<'LIST'
# game maps
de_dust2.bsp
# fastdl maps
de_dust2.bsp
# game wads
cs_assault.wad
# game models
leet.mdl
lekstok.mdl
# game skies
2desertbk.tga
arcnbk.tga
LIST
EOF
set +e
output=$(bash "${ROOT}/scripts/check-published-maps.sh" --from-image "${stub}" local/cs-server:ci 2>&1)
status=$?
set -e
[[ "${status}" -eq 1 ]] || fail "an image carrying lekstok.mdl was accepted"
assert_contains "uncleared model in the image is rejected" "${output}" "lekstok.mdl: not on the redistribution allowlist"
assert_contains "uncleared sky in the image is rejected" "${output}" "arcnbk.tga: not on the redistribution allowlist"
assert_not_contains "a stock model is not an uncleared extra" "${output}" "leet.mdl: not on the redistribution allowlist"
assert_not_contains "a stock sky is not an uncleared extra" "${output}" "2desertbk.tga: not on the redistribution allowlist"

# de_dust2_xmas ships no mesh. The image links every missing .nav into the
# state volume, which is what lets bots write it once.
# shellcheck disable=SC2016 # ${nav} is the image build's shell, not this test
assert_contains "missing nav meshes link into the state volume" \
    "$(cat "${ROOT}/scripts/image-layout.sh")" 'ln -s "/hlds/state/nav/${nav##*/}"'
# shellcheck disable=SC2016 # ${name} is the image build's shell, not this test
assert_contains "pinned maps get a nav link even when the bsp is not in the image" \
    "$(cat "${ROOT}/scripts/image-layout.sh")" 'nav="${cs}/maps/${name}.nav"'
assert_contains "publish check ignores state nav symlinks" \
    "$(cat "${ROOT}/scripts/check-published-maps.sh")" '/hlds/state/nav/*'
[[ ! -e "${ROOT}/maps/de_dust2_xmas.nav" && ! -e "${ROOT}/docs/cstrike/maps/de_dust2_xmas.nav" ]] ||
    fail "de_dust2_xmas should not ship a bundled .nav"

printf 'cleared map tests passed\n'
