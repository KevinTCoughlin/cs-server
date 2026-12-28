#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# scripts/fetch-maps.sh: a download is only used if it matches its pinned
# SHA-256, and only the map's own files (plus listed sound, model and sky
# extras) leave a zip. Runs a copy of the script in a scratch tree with
# `curl` stubbed, so it never touches the network or the real maps/ directory.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091 # lib.sh is linted on its own
source "${ROOT}/tests/lib.sh"

command -v zip >/dev/null 2>&1 || fail "zip is required to build the fixtures"
command -v unzip >/dev/null 2>&1 || fail "unzip is required (fetch-maps.sh uses it)"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
TREE="${WORK}/repo"
BIN="${WORK}/bin"
FIX="${WORK}/fixtures"
CACHE="${WORK}/cache"
CURL_CALLS="${WORK}/curl-calls"
mkdir -p "${TREE}/scripts" "${TREE}/maps" "${BIN}" "${FIX}"
cp "${ROOT}/scripts/fetch-maps.sh" "${TREE}/scripts/fetch-maps.sh"
MANIFEST="${TREE}/maps/manifest.tsv"

# Serves ${CURL_SERVE} as the download, or fails like an unreachable host.
cat > "${BIN}/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${CURL_CALLS}"
out=
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then
        out=$2
    fi
    shift
done
[ -n "${CURL_SERVE:-}" ] || exit 22
cp "${CURL_SERVE}" "${out}"
EOF
chmod +x "${BIN}/curl"

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# row <name> <url> <sha256> [license] [extras] [fastdl]: append a manifest row.
row() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$1" "$2" "$3" "${4-test-license}" "test author" "${5--}" "${6-no}" >> "${MANIFEST}"
}

# Start a case from an empty manifest, maps/, sound/ and cache.
reset() {
    rm -rf "${TREE}/maps" "${TREE}/sound" "${TREE}/models" "${TREE}/gfx" "${CACHE}"
    mkdir -p "${TREE}/maps"
    printf '# comment line\n\n' > "${MANIFEST}"
    : > "${CURL_CALLS}"
}

# fetch [VAR=value...] [-- map...]: run the scratch copy.
fetch() {
    local -a env_args=()
    while [[ "$#" -gt 0 && "$1" != "--" ]]; do
        env_args+=("$1")
        shift
    done
    [[ "$#" -eq 0 ]] || shift
    set +e
    output=$(env PATH="${BIN}:${PATH}" FETCH_MAPS_CACHE="${CACHE}" CURL_CALLS="${CURL_CALLS}" \
        ${env_args[@]+"${env_args[@]}"} bash "${TREE}/scripts/fetch-maps.sh" "$@" 2>&1)
    status=$?
    set -e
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

downloads() {
    wc -l < "${CURL_CALLS}" | tr -d ' '
}

# --- Fixtures ---------------------------------------------------------------
# A GoldSrc BSP starts with version 30 as a little-endian int.
printf '\036\000\000\000 plain bsp' > "${FIX}/plain.bsp"
printf 'not a map at all' > "${FIX}/junk.bin"

mkdir -p "${FIX}/pack/maps" "${FIX}/pack/sound/arena" "${FIX}/pack/sound/other" "${FIX}/pack/overviews"
printf '\036\000\000\000 arena bsp' > "${FIX}/pack/maps/arena.bsp"
printf 'arena nav' > "${FIX}/pack/maps/arena.nav"
printf 'arena notes' > "${FIX}/pack/arena.txt"
printf '\036\000\000\000 second bsp' > "${FIX}/pack/maps/second.bsp"
printf 'wav one' > "${FIX}/pack/sound/arena/horn.wav"
printf 'wav two' > "${FIX}/pack/sound/other/unlisted.wav"
printf '#!/bin/sh\necho pwned\n' > "${FIX}/pack/install.sh"
printf 'model' > "${FIX}/pack/arena.mdl"
printf 'overview' > "${FIX}/pack/overviews/arena.bmp"
printf 'WAD3 marble' > "${FIX}/pack/de_vegas.wad"
mkdir -p "${FIX}/pack/models/xmasblock" "${FIX}/pack/gfx/env" "${FIX}/pack/gfx/other"
printf 'sleigh' > "${FIX}/pack/models/xmasblock/lekstok.mdl"
printf 'unlisted model' > "${FIX}/pack/models/xmasblock/secret.mdl"
printf 'not a model' > "${FIX}/pack/models/xmasblock/evil.spr"
printf 'sky back' > "${FIX}/pack/gfx/env/arcnbk.tga"
printf 'sky up' > "${FIX}/pack/gfx/env/arcnup.tga"
printf 'not a sky' > "${FIX}/pack/gfx/other/arcnbk.tga"
(cd "${FIX}/pack" && zip -q -r "${FIX}/pack.zip" .)

mkdir -p "${FIX}/nobsp"
printf 'readme' > "${FIX}/nobsp/arena.txt"
(cd "${FIX}/nobsp" && zip -q -r "${FIX}/nobsp.zip" .)

PLAIN_SUM=$(sha256 "${FIX}/plain.bsp")
PACK_SUM=$(sha256 "${FIX}/pack.zip")
NOBSP_SUM=$(sha256 "${FIX}/nobsp.zip")
JUNK_SUM=$(sha256 "${FIX}/junk.bin")
URL="https://maps.example/file"

# --- A bare .bsp download ---------------------------------------------------
reset
row plain "${URL}" "${PLAIN_SUM}"
fetch CURL_SERVE="${FIX}/plain.bsp"
expect_ok "bare bsp"
cmp -s "${FIX}/plain.bsp" "${TREE}/maps/plain.bsp" || fail "bare bsp: maps/plain.bsp differs from the download"
assert_contains "bare bsp: summary" "${output}" "fetched 1 map(s)"
calls=$(cat "${CURL_CALLS}")
assert_contains "curl is restricted to https" "${calls}" "--proto =https --proto-redir =https"
assert_contains "curl has a size cap" "${calls}" "--max-filesize"

# Already present: skipped without a download. Named: fetched again, from cache.
fetch
expect_ok "present map"
assert_contains "present map is skipped" "${output}" "plain: present, skipping"
printf 'locally edited' > "${TREE}/maps/plain.bsp"
fetch -- plain
expect_ok "named map"
cmp -s "${FIX}/plain.bsp" "${TREE}/maps/plain.bsp" || fail "named map: was not re-fetched"
count=$(downloads)
assert_eq "verified downloads are cached by hash" 1 "${count}"

# --- A zip: only the map's own files and listed extras are extracted --------
reset
row arena "${URL}" "${PACK_SUM}" test-license sound/arena/horn.wav
row second "${URL}" "${PACK_SUM}"
row other "${URL}" "${PLAIN_SUM}"
fetch CURL_SERVE="${FIX}/pack.zip" -- arena second
expect_ok "zip pack"
extracted=$(cd "${TREE}" && find maps sound -type f | LC_ALL=C sort | tr '\n' ' ')
assert_eq "zip pack: exactly these files" \
    "maps/arena.bsp maps/arena.nav maps/arena.txt maps/manifest.tsv maps/second.bsp sound/arena/horn.wav " \
    "${extracted}"
cmp -s "${FIX}/pack/maps/arena.bsp" "${TREE}/maps/arena.bsp" || fail "zip pack: arena.bsp content differs"
cmp -s "${FIX}/pack/sound/arena/horn.wav" "${TREE}/sound/arena/horn.wav" || fail "zip pack: extra content differs"
count=$(downloads)
assert_eq "a pack shared by two rows downloads once" 1 "${count}"
assert_contains "only the named maps are fetched" "${output}" "fetched 2 map(s)"

# --- Integrity --------------------------------------------------------------
reset
row plain "${URL}" "${PLAIN_SUM}"
fetch CURL_SERVE="${FIX}/junk.bin"
expect_die "tampered download" "sha256 mismatch"
[[ ! -e "${TREE}/maps/plain.bsp" ]] || fail "tampered download: the map was installed anyway"
leftovers=$(find "${CACHE}" -type f | wc -l | tr -d ' ')
assert_eq "tampered download: nothing kept in the cache" 0 "${leftovers}"

reset
row plain "${URL}" "${PLAIN_SUM}"
fetch
expect_die "unreachable host" "download failed"

reset
row junk "${URL}" "${JUNK_SUM}"
fetch CURL_SERVE="${FIX}/junk.bin"
expect_die "wrong file type" "neither a zip nor a GoldSrc .bsp"

reset
row arena "${URL}" "${NOBSP_SUM}"
fetch CURL_SERVE="${FIX}/nobsp.zip"
expect_die "zip without the map" "zip has no arena.bsp"

reset
row arena "${URL}" "${PACK_SUM}" test-license sound/arena/missing.wav
fetch CURL_SERVE="${FIX}/pack.zip"
expect_die "zip without a listed extra" "zip has no sound/arena/missing.wav"
[[ ! -e "${TREE}/maps/arena.bsp" ]] || fail "zip without a listed extra: the map was installed anyway"

reset
row arena "${URL}" "${PACK_SUM}" test-license de_vegas.wad,sound/arena/missing.wav
fetch CURL_SERVE="${FIX}/pack.zip"
expect_die "zip with wad and missing extra" "zip has no sound/arena/missing.wav"
[[ ! -e "${TREE}/maps/arena.bsp" ]] || fail "zip with wad and missing extra: the map was installed anyway"
[[ ! -e "${TREE}/maps/wads/de_vegas.wad" ]] || fail "zip with wad and missing extra: the wad was installed anyway"

reset
row plain "${URL}" "${PLAIN_SUM}" test-license sound/arena/horn.wav
fetch CURL_SERVE="${FIX}/plain.bsp"
expect_die "extras on a bare bsp" "extras need a zip download"

# --- Manifest validation: rejected before anything is downloaded ------------
# expect_rejected <description> <message> <row args...>
expect_rejected() {
    local description="$1" message="$2" count
    shift 2
    reset
    row "$@"
    fetch CURL_SERVE="${FIX}/pack.zip"
    expect_die "${description}" "${message}"
    count=$(downloads)
    assert_eq "${description}: nothing downloaded" 0 "${count}"
}

expect_rejected "http url" "only https URLs are allowed" plain "http://maps.example/file" "${PLAIN_SUM}"
expect_rejected "file url" "only https URLs are allowed" plain "file:///etc/passwd" "${PLAIN_SUM}"
expect_rejected "short checksum" "sha256 must be 64 lowercase hex chars" plain "${URL}" abc123
expect_rejected "uppercase checksum" "sha256 must be 64 lowercase hex chars" plain "${URL}" "${PLAIN_SUM^^}"
expect_rejected "path in the map name" "bad map name" ../plain "${URL}" "${PLAIN_SUM}"
expect_rejected "dotfile map name" "bad map name" .plain "${URL}" "${PLAIN_SUM}"
EXTRA_RULE="must be sound/<path>.wav, models/<path>.mdl, gfx/env/<name>.tga or <name>.wad"
expect_rejected "extra outside sound/" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license install.sh
expect_rejected "extra that is not a wav" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license sound/arena/horn.sh
expect_rejected "extra with a parent path" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license sound/../../horn.wav
expect_rejected "second extra is bad" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license sound/arena/horn.wav,/etc/x.wav
expect_rejected "wad in a subdirectory" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license wads/de_vegas.wad
expect_rejected "wad with a parent segment" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license a..b.wad
expect_rejected "model with a parent segment" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license models/../../x.mdl
expect_rejected "model that is not an mdl" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license models/xmasblock/evil.spr
expect_rejected "model outside models/" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license xmasblock/lekstok.mdl
expect_rejected "absolute model path" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license /models/xmasblock/lekstok.mdl
expect_rejected "sky outside gfx/env/" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license gfx/other/arcnbk.tga
expect_rejected "sky in a subdirectory" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license gfx/env/sub/arcnbk.tga
expect_rejected "sky with a parent segment" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license gfx/env/../arcnbk.tga
expect_rejected "sky that is not a tga" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license gfx/env/arcnbk.tga.txt
expect_rejected "hidden sky name" "${EXTRA_RULE}" arena "${URL}" "${PACK_SUM}" test-license gfx/env/.arcnbk.tga

expect_rejected "empty license column" "license column is empty" plain "${URL}" "${PLAIN_SUM}" ""

# A row that stops before the license column.
reset
printf 'plain\t%s\t%s\n' "${URL}" "${PLAIN_SUM}" >> "${MANIFEST}"
fetch CURL_SERVE="${FIX}/plain.bsp"
expect_die "row without a license column" "license column is empty"
count=$(downloads)
assert_eq "row without a license column: nothing downloaded" 0 "${count}"

# Empty columns keep their place: an empty extras column means no extras, and
# must not pull the fastdl value into its slot.
reset
row plain "${URL}" "${PLAIN_SUM}" test-license "" yes
fetch CURL_SERVE="${FIX}/plain.bsp"
expect_ok "empty extras column"
cmp -s "${FIX}/plain.bsp" "${TREE}/maps/plain.bsp" || fail "empty extras column: the map was not installed"

# A host populate writes the bsp and the extras outside the repo tree.
reset
mkdir -p "${TREE}/host"
row arena "${URL}" "${PACK_SUM}" test-license sound/arena/horn.wav
fetch FETCH_MAPS_DEST="${TREE}/host/maps" FETCH_MAPS_ROOT="${TREE}/host" CURL_SERVE="${FIX}/pack.zip" -- arena
expect_ok "host destination"
cmp -s "${FIX}/pack/maps/arena.bsp" "${TREE}/host/maps/arena.bsp" || fail "host destination: bsp"
cmp -s "${FIX}/pack/sound/arena/horn.wav" "${TREE}/host/sound/arena/horn.wav" || fail "host destination: extra"
[[ ! -e "${TREE}/maps/arena.bsp" ]] || fail "host destination: also wrote the repo maps/ tree"

# A wad extra lands under maps/wads/ for a repo fetch, and a .res is written
# when the zip did not have one, so a client is told to download the wad.
reset
row arena "${URL}" "${PACK_SUM}" test-license de_vegas.wad
fetch CURL_SERVE="${FIX}/pack.zip" -- arena
expect_ok "wad extra"
cmp -s "${FIX}/pack/maps/arena.bsp" "${TREE}/maps/arena.bsp" || fail "wad extra: bsp"
cmp -s "${FIX}/pack/de_vegas.wad" "${TREE}/maps/wads/de_vegas.wad" || fail "wad extra: wad was not written under maps/wads"
[[ "$(cat "${TREE}/maps/arena.res")" == "de_vegas.wad" ]] || fail "wad extra: .res should list de_vegas.wad, got $(cat "${TREE}/maps/arena.res" 2>/dev/null || true)"
[[ ! -e "${TREE}/de_vegas.wad" ]] || fail "wad extra: also wrote the repo root"

# Host populate: the wad sits beside maps/, where the file mount expects it.
reset
mkdir -p "${TREE}/host"
row arena "${URL}" "${PACK_SUM}" test-license de_vegas.wad
fetch FETCH_MAPS_DEST="${TREE}/host/maps" FETCH_MAPS_ROOT="${TREE}/host" CURL_SERVE="${FIX}/pack.zip" -- arena
expect_ok "host wad"
cmp -s "${FIX}/pack/de_vegas.wad" "${TREE}/host/de_vegas.wad" || fail "host wad: not beside maps/"
[[ -f "${TREE}/host/maps/arena.res" ]] || fail "host wad: missing .res"
[[ ! -e "${TREE}/host/maps/wads/de_vegas.wad" ]] || fail "host wad: wrote maps/wads as well"

# A model and a sky are extracted. A repo fetch keeps them under maps/ so
# install-maps.sh can apply MAP_POLICY. An unlisted file in the same zip stays
# there. The generated .res lists the wad only; the archive's own .res is what
# tells a client about models and skies when the zip has one.
reset
row arena "${URL}" "${PACK_SUM}" test-license \
    "de_vegas.wad,sound/arena/horn.wav,models/xmasblock/lekstok.mdl,gfx/env/arcnbk.tga"
fetch CURL_SERVE="${FIX}/pack.zip" -- arena
expect_ok "model and sky extras"
cmp -s "${FIX}/pack/models/xmasblock/lekstok.mdl" "${TREE}/maps/models/xmasblock/lekstok.mdl" ||
    fail "model and sky extras: model was not written under maps/models"
cmp -s "${FIX}/pack/gfx/env/arcnbk.tga" "${TREE}/maps/gfx/env/arcnbk.tga" ||
    fail "model and sky extras: sky was not written under maps/gfx"
cmp -s "${FIX}/pack/sound/arena/horn.wav" "${TREE}/sound/arena/horn.wav" ||
    fail "model and sky extras: sound extra moved"
cmp -s "${FIX}/pack/de_vegas.wad" "${TREE}/maps/wads/de_vegas.wad" ||
    fail "model and sky extras: wad moved"
[[ ! -e "${TREE}/models/xmasblock/lekstok.mdl" ]] || fail "model and sky extras: also wrote the repo root"
[[ ! -e "${TREE}/maps/models/xmasblock/secret.mdl" ]] || fail "model and sky extras: extracted an unlisted model"
[[ ! -e "${TREE}/maps/gfx/env/arcnup.tga" ]] || fail "model and sky extras: extracted an unlisted sky"
[[ ! -e "${TREE}/gfx/env/arcnbk.tga" ]] || fail "model and sky extras: wrote gfx/ at the repo root"
[[ "$(cat "${TREE}/maps/arena.res")" == "de_vegas.wad" ]] ||
    fail "model and sky extras: .res should list only the wad, got $(cat "${TREE}/maps/arena.res" 2>/dev/null || true)"

reset
row arena "${URL}" "${PACK_SUM}" test-license models/xmasblock/missing.mdl
fetch CURL_SERVE="${FIX}/pack.zip"
expect_die "zip without a listed model" "zip has no models/xmasblock/missing.mdl"
[[ ! -e "${TREE}/maps/arena.bsp" ]] || fail "zip without a listed model: the map was installed anyway"
[[ ! -e "${TREE}/maps/models/xmasblock/lekstok.mdl" ]] || fail "zip without a listed model: a model was installed anyway"

reset
row arena "${URL}" "${PACK_SUM}" test-license gfx/env/missing.tga
fetch CURL_SERVE="${FIX}/pack.zip"
expect_die "zip without a listed sky" "zip has no gfx/env/missing.tga"
[[ ! -e "${TREE}/maps/arena.bsp" ]] || fail "zip without a listed sky: the map was installed anyway"

# Host populate: models and skies sit beside maps/, where the file mounts are.
reset
mkdir -p "${TREE}/host"
row arena "${URL}" "${PACK_SUM}" test-license "models/xmasblock/lekstok.mdl,gfx/env/arcnbk.tga"
fetch FETCH_MAPS_DEST="${TREE}/host/maps" FETCH_MAPS_ROOT="${TREE}/host" CURL_SERVE="${FIX}/pack.zip" -- arena
expect_ok "host model and sky"
cmp -s "${FIX}/pack/maps/arena.bsp" "${TREE}/host/maps/arena.bsp" || fail "host model and sky: bsp"
cmp -s "${FIX}/pack/models/xmasblock/lekstok.mdl" "${TREE}/host/models/xmasblock/lekstok.mdl" ||
    fail "host model and sky: model was not beside maps/"
cmp -s "${FIX}/pack/gfx/env/arcnbk.tga" "${TREE}/host/gfx/env/arcnbk.tga" ||
    fail "host model and sky: sky was not beside maps/"
[[ ! -e "${TREE}/host/maps/models/xmasblock/lekstok.mdl" ]] || fail "host model and sky: also wrote maps/models"
[[ ! -e "${TREE}/host/maps/gfx/env/arcnbk.tga" ]] || fail "host model and sky: also wrote maps/gfx"

# GameBanana packs nest the game files under one directory. The extra match
# has to accept that prefix, and an archive .res has to be kept as shipped.
mkdir -p "${FIX}/prefixed/de_dust2_xmas/maps" \
    "${FIX}/prefixed/de_dust2_xmas/models/xmasblock" \
    "${FIX}/prefixed/de_dust2_xmas/gfx/env" \
    "${FIX}/prefixed/de_dust2_xmas/sound/xmasblock"
printf '\036\000\000\000 xmas bsp' > "${FIX}/prefixed/de_dust2_xmas/maps/de_dust2_xmas.bsp"
printf 'gfx/env/arcnbk.tga\nmodels/xmasblock/lekstok.mdl\n' > "${FIX}/prefixed/de_dust2_xmas/maps/de_dust2_xmas.res"
printf 'sleigh' > "${FIX}/prefixed/de_dust2_xmas/models/xmasblock/lekstok.mdl"
printf 'sky' > "${FIX}/prefixed/de_dust2_xmas/gfx/env/arcnbk.tga"
printf 'wind' > "${FIX}/prefixed/de_dust2_xmas/sound/xmasblock/coolwind2.wav"
(cd "${FIX}/prefixed" && zip -q -r "${FIX}/prefixed.zip" .)
PREFIXED_SUM=$(sha256 "${FIX}/prefixed.zip")
reset
row de_dust2_xmas "${URL}" "${PREFIXED_SUM}" test-license \
    "sound/xmasblock/coolwind2.wav,models/xmasblock/lekstok.mdl,gfx/env/arcnbk.tga"
fetch CURL_SERVE="${FIX}/prefixed.zip" -- de_dust2_xmas
expect_ok "prefixed archive"
cmp -s "${FIX}/prefixed/de_dust2_xmas/maps/de_dust2_xmas.bsp" "${TREE}/maps/de_dust2_xmas.bsp" ||
    fail "prefixed archive: bsp"
cmp -s "${FIX}/prefixed/de_dust2_xmas/maps/de_dust2_xmas.res" "${TREE}/maps/de_dust2_xmas.res" ||
    fail "prefixed archive: the zip's .res was replaced"
cmp -s "${FIX}/prefixed/de_dust2_xmas/models/xmasblock/lekstok.mdl" "${TREE}/maps/models/xmasblock/lekstok.mdl" ||
    fail "prefixed archive: model"
cmp -s "${FIX}/prefixed/de_dust2_xmas/gfx/env/arcnbk.tga" "${TREE}/maps/gfx/env/arcnbk.tga" ||
    fail "prefixed archive: sky"
cmp -s "${FIX}/prefixed/de_dust2_xmas/sound/xmasblock/coolwind2.wav" "${TREE}/sound/xmasblock/coolwind2.wav" ||
    fail "prefixed archive: sound"

# The real manifest's extras have to be paths this script accepts. Nothing is
# downloaded: the rows are checked and then skipped.
reset
cp "${ROOT}/maps/manifest.tsv" "${MANIFEST}"
fetch FETCH_MAPS_VALIDATE_ONLY=1
expect_ok "real manifest"
count=$(downloads)
assert_eq "real manifest: nothing downloaded" 0 "${count}"
assert_contains "real manifest: validation finished" "${output}" "validated manifest entries"
grep -q $'^de_dust2_xmas\t' "${ROOT}/maps/manifest.tsv" || fail "real manifest: de_dust2_xmas row missing"

# --- Error cleanup, EOF without newline, and host nav permissions -----------

# A failed fetch_one (via die/exit) must clean up its scratch work directory.
reset
row arena "${URL}" "${NOBSP_SUM}"
FAIL_TMP="${WORK}/fail-tmp"
MKTEMP_BIN="${WORK}/mktemp-bin"
mkdir -p "${FAIL_TMP}" "${MKTEMP_BIN}"
REAL_MKTEMP=$(command -v mktemp)
cat > "${MKTEMP_BIN}/mktemp" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-d" ] && [ "$#" -eq 1 ]; then
    exec "${REAL_MKTEMP}" -d "${FAIL_TMP}/tmp.XXXXXX"
fi
exec "${REAL_MKTEMP}" "$@"
EOF
chmod +x "${MKTEMP_BIN}/mktemp"
fetch PATH="${MKTEMP_BIN}:${BIN}:${PATH}" REAL_MKTEMP="${REAL_MKTEMP}" FAIL_TMP="${FAIL_TMP}" CURL_SERVE="${FIX}/nobsp.zip"
expect_die "failed zip cleans temp dir" "zip has no arena.bsp"
leftovers=$(find "${FAIL_TMP}" -mindepth 1 | wc -l | tr -d ' ')
assert_eq "failed fetch leaves no temp directories in TMPDIR" "0" "${leftovers}"

# A final manifest row without a trailing newline must still be fetched.
reset
printf '%s\t%s\t%s\ttest-license\ttest author\t-\tno' "plain" "${URL}" "${PLAIN_SUM}" > "${MANIFEST}"
fetch CURL_SERVE="${FIX}/plain.bsp"
expect_ok "manifest without trailing newline"
cmp -s "${FIX}/plain.bsp" "${TREE}/maps/plain.bsp" ||
    fail "manifest without trailing newline: plain.bsp was not fetched"

# Re-running scripts/fetch-maps-host.sh must keep placeholder nav/*.nav files
# mode 666 so the rootless container user can still write generated nav meshes.
reset
mkdir -p "${TREE}/config"
cp "${ROOT}/scripts/fetch-maps-host.sh" "${ROOT}/scripts/overlay-host-maps.sh" \
    "${ROOT}/scripts/movement-maps.sh" "${TREE}/scripts/"
cp "${ROOT}/config/mapcycle-climb.txt" "${ROOT}/config/mapcycle-surf.txt" \
    "${ROOT}/config/mapcycle-movement.txt" "${TREE}/config/"
row plain "${URL}" "${PLAIN_SUM}"
HOST_NAV="${WORK}/host-nav"
env PATH="${BIN}:${PATH}" FETCH_MAPS_CACHE="${CACHE}" CURL_CALLS="${CURL_CALLS}" \
    CURL_SERVE="${FIX}/plain.bsp" MAPS_HOST="${HOST_NAV}" \
    bash "${TREE}/scripts/fetch-maps-host.sh" plain >/dev/null
assert_eq "first host fetch creates mode 666 nav file" "666" "$(mode_of "${HOST_NAV}/nav/plain.nav")"
env PATH="${BIN}:${PATH}" FETCH_MAPS_CACHE="${CACHE}" CURL_CALLS="${CURL_CALLS}" \
    CURL_SERVE="${FIX}/plain.bsp" MAPS_HOST="${HOST_NAV}" \
    bash "${TREE}/scripts/fetch-maps-host.sh" plain >/dev/null
assert_eq "second host fetch preserves mode 666 nav file" "666" "$(mode_of "${HOST_NAV}/nav/plain.nav")"
assert_eq "host fetch keeps regular map files mode 644" "644" "$(mode_of "${HOST_NAV}/maps/plain.bsp")"

printf 'fetch-maps tests passed\n'
