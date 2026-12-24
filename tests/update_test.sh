#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# cs-server-update against stubbed curl, podman, and systemctl. No network
# and no running server.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
STUBS="${WORK}/stubs"
QUAD="${WORK}/quadlet"
STATE="${WORK}/state"
LOCK="${WORK}/lock"
mkdir -p "${STUBS}" "${QUAD}" "${STATE}" "${WORK}/home"
REV=0123456789abcdef0123456789abcdef01234567
SHORT=${REV:0:7}
NEW=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OLD=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
MOVE=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc

cat > "${STUBS}/curl" <<'EOF'
#!/bin/bash
dest="" hdr="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) dest=$2; shift 2 ;;
        -D) hdr=$2; shift 2 ;;
        -H | -w | --max-time) shift 2 ;;
        -sS) shift ;;
        http*) url=$1; shift ;;
        *) shift ;;
    esac
done
printf '%s\n' "${url}" >> "${CURL_LOG}"
printf 'HTTP/1.1 200\r\nETag: "t1"\r\n\r\n' > "${hdr}"
case "${url}" in
    */check-runs*) cp "${FIX}/checks.json" "${dest}" ;;
    */status) cp "${FIX}/status.json" "${dest}" ;;
    */releases/latest) cp "${FIX}/release.json" "${dest}" ;;
    */commits/*) cp "${FIX}/commit.json" "${dest}" ;;
    *) printf 'no fixture for %s\n' "${url}" >&2; exit 1 ;;
esac
printf '200\n'
EOF

cat > "${STUBS}/podman" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${PODMAN_LOG}"
case "$1" in
    pull)
        printf '%s\n' "$2" > "${LAST_PULL}"
        [[ "${FAIL_PULL:-0}" == 1 ]] && exit 1
        if [[ -n "${FAIL_PULL_MATCH:-}" && "$2" == *"${FAIL_PULL_MATCH}"* ]]; then
            exit 1
        fi
        exit 0
        ;;
    tag)
        [[ "${FAIL_TAG:-0}" == 1 ]] && exit 1
        exit 0
        ;;
    image)
        if [[ "$2" == exists ]]; then
            # Only the refs listed in LOCAL_IMAGES are in the local store.
            grep -qxF -- "$3" "${LOCAL_IMAGES}" 2>/dev/null
            exit $?
        fi
        ref=""
        [[ -f "${LAST_PULL}" ]] && ref=$(cat "${LAST_PULL}")
        if [[ "$*" == *'{{.Digest}}'* && "${*: -1}" == *:sha-* ]]; then
            # The build that holds a sha tag now.
            printf '%s\n' "${FAKE_HELD_DIGEST:-${FAKE_DIGEST}}"
        elif [[ "$*" == *revision* ]]; then
            if [[ "${ref}" == *cs-server-movement* ]]; then
                printf '%s\n' "${FAKE_REV_MOVEMENT:-${FAKE_REV}}"
            else
                printf '%s\n' "${FAKE_REV}"
            fi
        elif [[ "${ref}" == *cs-server-movement* ]]; then
            printf '%s\n' "${FAKE_DIGEST_MOVEMENT:-${FAKE_DIGEST}}"
        else
            printf '%s\n' "${FAKE_DIGEST}"
        fi
        ;;
    *) exit 1 ;;
esac
EOF

cat > "${STUBS}/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${SYSTEMCTL_LOG}"
if [[ "${FAIL_DAEMON_RELOAD:-0}" == 1 && "$*" == *"daemon-reload"* ]]; then
    exit 1
fi
exit 0
EOF

cat > "${STUBS}/cs-players" <<'EOF'
#!/bin/bash
port="${2:-0}"
n=0
[[ -f "${PLAYER_COUNT}" ]] && n=$(cat "${PLAYER_COUNT}")
n=$((n + 1))
printf '%s\n' "${n}" > "${PLAYER_COUNT}"
pn=0
[[ -f "${PLAYER_COUNT}.${port}" ]] && pn=$(cat "${PLAYER_COUNT}.${port}")
pn=$((pn + 1))
printf '%s\n' "${pn}" > "${PLAYER_COUNT}.${port}"
if [[ "${PLAYER_MODE:-ok}" == "busy" ]]; then
    printf 'humans=2 players=2 bots=0 map=de_dust2\n'
    exit 0
fi
if [[ "${PLAYER_MODE:-ok}" == "down" && "${n}" -ge 5 ]]; then
    printf 'unknown\n' >&2
    exit 2
fi
if [[ -n "${HEALTH_FAIL_PORT:-}" && "${port}" == "${HEALTH_FAIL_PORT}" && "${pn}" -ge 5 ]]; then
    printf 'unknown\n' >&2
    exit 2
fi
printf 'humans=0 players=0 bots=0 map=de_dust2\n'
EOF

cat > "${STUBS}/flock" <<'EOF'
#!/bin/bash
# Real flock, so two holders of one file still exclude each other.
exec /usr/bin/flock "$@"
EOF
chmod +x "${STUBS}/"*

FIX="${WORK}/fix"
mkdir -p "${FIX}"
printf '{"sha":"%s","commit":{"message":"feat: roll the servers\\n\\nNotes."}}\n' "${REV}" > "${FIX}/commit.json"
printf '{"check_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}\n' > "${FIX}/checks.json"
printf '{"state":"success","statuses":[{"state":"success"}]}\n' > "${FIX}/status.json"
printf '{"tag_name":"v9.9.9","body":"Bug fixes only."}\n' > "${FIX}/release.json"

unit_file() {
    local digest="${1:-${OLD}}"
    cat > "${QUAD}/scoutzknivez.container" <<EOF
[Container]
Image=ghcr.io/kevintcoughlin/cs-server:old@${digest}
ContainerName=scoutzknivez
EOF
}

run_update() {
    local -a extra=("$@")
    : > "${WORK}/curl.log"
    : > "${WORK}/podman.log"
    : > "${WORK}/systemctl.log"
    rm -f "${WORK}/players.n" "${WORK}/last-pull"
    rm -f "${WORK}/players.n".*
    rm -rf "${STATE}"
    mkdir -p "${STATE}"
    set +e
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${WORK}/home" \
        CURL_LOG="${WORK}/curl.log" PODMAN_LOG="${WORK}/podman.log" \
        SYSTEMCTL_LOG="${WORK}/systemctl.log" FIX="${FIX}" \
        FAKE_REV="${REV}" FAKE_DIGEST="${NEW}" \
        FAKE_REV_MOVEMENT="${FAKE_REV_MOVEMENT:-${REV}}" \
        FAKE_DIGEST_MOVEMENT="${FAKE_DIGEST_MOVEMENT:-${MOVE}}" \
        LAST_PULL="${WORK}/last-pull" \
        PLAYER_COUNT="${WORK}/players.n" PLAYER_MODE="${PLAYER_MODE:-ok}" \
        HEALTH_FAIL_PORT="${HEALTH_FAIL_PORT:-}" \
        FAIL_PULL="${FAIL_PULL:-0}" FAIL_PULL_MATCH="${FAIL_PULL_MATCH:-}" \
        FAIL_TAG="${FAIL_TAG:-0}" FAKE_HELD_DIGEST="${FAKE_HELD_DIGEST:-}" \
        FAIL_DAEMON_RELOAD="${FAIL_DAEMON_RELOAD:-0}" \
        LOCAL_IMAGES="${WORK}/local-images" \
        CS_QUADLET_DIR="${QUAD}" CS_UPDATE_STATE_DIR="${STATE}" \
        CS_UPDATE_ENV="${WORK}/no-env" CS_UPDATE_UNITS="${WORK}/units" \
        CS_UPDATE_TOKEN_FILE="${WORK}/no-token" \
        CS_PLAYERS="${STUBS}/cs-players" CS_MAINTENANCE_LOCK="${LOCK}" \
        CS_UPDATE_HEALTH_TRIES=1 CS_UPDATE_HEALTH_SLEEP=0 CS_IDLE_SAMPLE_GAP=0 \
        CHANNEL="${CHANNEL:-main}" \
        bash "${ROOT}/ops/cs-server-update" "${extra[@]}" 2>&1)
    status=$?
    set -e
}

printf 'scoutzknivez 27015\n' > "${WORK}/units"
unit_file
CHANNEL=main PLAYER_MODE=ok FAIL_PULL=0 run_update --dry-run
[[ "${status}" -eq 0 ]] || fail "dry-run main: ${output}"
assert_contains "dry-run names the sha tag" "${output}" "sha-${SHORT}"
assert_contains "dry-run names the new digest" "${output}" "${NEW}"
assert_contains "dry-run does not apply" "${output}" "would set"
assert_not_contains "dry-run does not restart" "$(cat "${WORK}/systemctl.log")" "restart"
assert_eq "dry-run leaves the unit" "ghcr.io/kevintcoughlin/cs-server:old@${OLD}" \
    "$(sed -n 's/^Image=//p' "${QUAD}/scoutzknivez.container")"

unit_file "${NEW}"
run_update --dry-run
assert_contains "same digest is a no-op" "${output}" "already pinned to ${NEW}"

printf '{"check_runs":[{"name":"CI","status":"in_progress","conclusion":null}]}\n' > "${FIX}/checks.json"
printf '{"state":"pending","statuses":[{"state":"pending"}]}\n' > "${FIX}/status.json"
unit_file
run_update --dry-run
assert_contains "pending CI waits" "${output}" "still running"

printf '{"check_runs":[{"name":"CI","status":"completed","conclusion":"failure"}]}\n' > "${FIX}/checks.json"
printf '{"state":"failure","statuses":[{"state":"failure"}]}\n' > "${FIX}/status.json"
run_update --dry-run
assert_contains "failed CI does not roll" "${output}" "CI for ${SHORT} failed"

printf '{"sha":"%s","commit":{"message":"docs: note [skip deploy]"}}\n' "${REV}" > "${FIX}/commit.json"
printf '{"check_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}\n' > "${FIX}/checks.json"
printf '{"state":"success","statuses":[{"state":"success"}]}\n' > "${FIX}/status.json"
run_update --dry-run
assert_contains "skip deploy is honored" "${output}" "marked manual"
assert_contains "skip deploy does not open an issue without a token" "${output}" "journal only"

printf '{"sha":"%s","commit":{"message":"feat: roll the servers"}}\n' "${REV}" > "${FIX}/commit.json"
CHANNEL=release
printf '{"tag_name":"v9.9.9","body":"This is BREAKING"}\n' > "${FIX}/release.json"
run_update --dry-run
assert_contains "breaking release is skipped" "${output}" "needs a human"

printf '{"tag_name":"v9.9.9","body":"Bug fixes only."}\n' > "${FIX}/release.json"
run_update --dry-run
assert_contains "release channel uses the version tag" "${output}" "cs-server:9.9.9@${NEW}"

CHANNEL=main PLAYER_MODE=busy
run_update --now
assert_contains "humans block a manual run" "${output}" "human player"
assert_not_contains "humans do not restart" "$(cat "${WORK}/systemctl.log")" "restart"

PLAYER_MODE=down
unit_file
run_update --now
[[ "${status}" -ne 0 ]] || fail "health failure should be non-zero: ${output}"
assert_contains "health failure rolls back" "${output}" "ROLLING BACK"
assert_contains "rollback is loud" "${output}" "ROLLBACK FAILED"
assert_eq "unit is restored" "ghcr.io/kevintcoughlin/cs-server:old@${OLD}" \
    "$(sed -n 's/^Image=//p' "${QUAD}/scoutzknivez.container")"
assert_contains "backup ran first" "$(cat "${WORK}/systemctl.log")" "start cs-server-backup.service"

PLAYER_MODE=ok
exec 8>>"${LOCK}"
/usr/bin/flock -n 8
run_update --now
/usr/bin/flock -u 8
exec 8>&-
assert_contains "shared lock skips the run" "${output}" "another maintenance job"
[[ "${status}" -eq 0 ]] || fail "lock contention should not fail the unit: ${output}"

printf 'cs-server-movement 27016 localhost/cs-server:movement-local\n' >> "${WORK}/units"
run_update --dry-run
assert_contains "local movement image is not rolled" "${output}" "local image"

# Two registries. The sidecar shares the movement digest and rolls back with
# the game unit. The default image is a separate group.
write_unit() {
    local name="$1" image="$2"
    cat > "${QUAD}/${name}.container" <<EOF
[Container]
Image=${image}
ContainerName=${name}
EOF
}
image_of() { sed -n 's/^Image=//p' "${QUAD}/$1.container"; }

printf 'scoutzknivez 27015\ncs-server-movement 27016 ghcr.io/kevintcoughlin/cs-server-movement cs-fastdl-movement\n' > "${WORK}/units"
unit_file
write_unit cs-server-movement "localhost/cs-server:movement-cfd95fa"
write_unit cs-fastdl-movement "localhost/cs-server:movement-cfd95fa"
CHANNEL=main PLAYER_MODE=ok FAIL_PULL=0 HEALTH_FAIL_PORT='' run_update --dry-run
assert_contains "movement dry-run uses its own repository" "${output}" \
    "ghcr.io/kevintcoughlin/cs-server-movement:sha-${SHORT}@${MOVE}"
assert_contains "sidecar dry-run matches the game unit" "${output}" \
    "dry-run: cs-fastdl-movement would set Image=ghcr.io/kevintcoughlin/cs-server-movement:sha-${SHORT}@${MOVE}"
assert_contains "default image is still rolled" "${output}" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}"
assert_eq "dry-run leaves the sidecar" "localhost/cs-server:movement-cfd95fa" \
    "$(image_of cs-fastdl-movement)"

PLAYER_MODE=ok HEALTH_FAIL_PORT='' run_update --now
[[ "${status}" -eq 0 ]] || fail "two-image rollout: ${output}"
assert_eq "scoutz is pinned to the default digest" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}" "$(image_of scoutzknivez)"
assert_eq "movement game unit is pinned to the movement digest" \
    "ghcr.io/kevintcoughlin/cs-server-movement:sha-${SHORT}@${MOVE}" "$(image_of cs-server-movement)"
assert_eq "sidecar is pinned to the same digest" \
    "$(image_of cs-server-movement)" "$(image_of cs-fastdl-movement)"
assert_contains "both movement units restarted" "$(cat "${WORK}/systemctl.log")" "restart cs-fastdl-movement"
assert_contains "movement unit without a host mount is called out" "${output}" "no /maps-local mount"
printf 'Volume=/tmp/cs-maps:/maps-local:ro,Z\n' >> "${QUAD}/cs-server-movement.container"
printf 'Volume=/tmp/cs-maps:/maps-local:ro,Z\n' >> "${QUAD}/cs-fastdl-movement.container"
run_update --dry-run
assert_not_contains "a mounted movement unit is not warned" "${output}" "no /maps-local mount"

# A port that dies after the restart restores that image only.
unit_file
write_unit cs-server-movement "localhost/cs-server:movement-cfd95fa"
write_unit cs-fastdl-movement "localhost/cs-server:movement-cfd95fa"
HEALTH_FAIL_PORT=27016 run_update --now
[[ "${status}" -ne 0 ]] || fail "movement health failure should be non-zero: ${output}"
assert_contains "movement health failure rolls the group back" "${output}" "ROLLING BACK"
assert_eq "movement game unit is restored" "localhost/cs-server:movement-cfd95fa" \
    "$(image_of cs-server-movement)"
assert_eq "sidecar is restored with the game unit" "localhost/cs-server:movement-cfd95fa" \
    "$(image_of cs-fastdl-movement)"
assert_eq "the other image stays on its new digest" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}" "$(image_of scoutzknivez)"
HEALTH_FAIL_PORT=

# The image column can be omitted when the Quadlet already names the repository.
# The sidecar file is picked up from its name.
printf 'cs-server-movement 27016\n' > "${WORK}/units"
write_unit cs-server-movement "ghcr.io/kevintcoughlin/cs-server-movement:old@${OLD}"
write_unit cs-fastdl-movement "ghcr.io/kevintcoughlin/cs-server-movement:old@${OLD}"
run_update --dry-run
assert_contains "repository is taken from the Quadlet" "${output}" \
    "ghcr.io/kevintcoughlin/cs-server-movement:sha-${SHORT}@${MOVE}"
assert_contains "named sidecar is included without a column" "${output}" "cs-fastdl-movement"
assert_not_contains "derived movement image is not the default repository" \
    "$(cat "${WORK}/podman.log")" "ghcr.io/kevintcoughlin/cs-server:main"

# A movement pull failure does not block the default image, and does not
# rewrite the movement units.
printf 'scoutzknivez 27015\ncs-server-movement 27016 ghcr.io/kevintcoughlin/cs-server-movement cs-fastdl-movement\n' > "${WORK}/units"
unit_file
write_unit cs-server-movement "localhost/cs-server:movement-cfd95fa"
write_unit cs-fastdl-movement "localhost/cs-server:movement-cfd95fa"
FAIL_PULL_MATCH=cs-server-movement run_update --now
[[ "${status}" -eq 0 ]] || fail "one image failing to pull should not fail the run: ${output}"
assert_contains "the failed image is left" "${output}" "could not resolve"
assert_eq "failed movement unit is unchanged" "localhost/cs-server:movement-cfd95fa" \
    "$(image_of cs-server-movement)"
assert_eq "default image still rolled" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}" "$(image_of scoutzknivez)"
FAIL_PULL_MATCH=

# Per-unit channel: a stable server on releases beside a test server on main,
# both from the default repository. CHANNEL (update.env) is only the default.
printf 'scoutzknivez 27015 channel=release\ncs-server-next 27017 ghcr.io/kevintcoughlin/cs-server channel=main\n' > "${WORK}/units"
unit_file
write_unit cs-server-next "ghcr.io/kevintcoughlin/cs-server:old@${OLD}"
printf '{"tag_name":"v9.9.9","body":"Bug fixes only."}\n' > "${FIX}/release.json"
CHANNEL=main run_update --dry-run
[[ "${status}" -eq 0 ]] || fail "mixed channels dry-run: ${output}"
assert_contains "release unit follows the release tag" "${output}" \
    "dry-run: scoutzknivez would set Image=ghcr.io/kevintcoughlin/cs-server:9.9.9@${NEW}"
assert_contains "main unit follows the main branch" "${output}" \
    "dry-run: cs-server-next would set Image=ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}"

CHANNEL=main run_update --now
[[ "${status}" -eq 0 ]] || fail "mixed channels rollout: ${output}"
assert_eq "stable unit is pinned to the release" \
    "ghcr.io/kevintcoughlin/cs-server:9.9.9@${NEW}" "$(image_of scoutzknivez)"
assert_eq "test unit is pinned to main" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}" "$(image_of cs-server-next)"

# A release that needs a human holds the stable unit only; main still rolls.
printf '{"tag_name":"v9.9.9","body":"This is BREAKING"}\n' > "${FIX}/release.json"
unit_file
write_unit cs-server-next "ghcr.io/kevintcoughlin/cs-server:old@${OLD}"
CHANNEL=main run_update --now
[[ "${status}" -eq 0 ]] || fail "breaking release with a main unit: ${output}"
assert_contains "breaking release is reported" "${output}" "needs a human"
assert_eq "stable unit waits for a human" \
    "ghcr.io/kevintcoughlin/cs-server:old@${OLD}" "$(image_of scoutzknivez)"
assert_eq "test unit still rolls to main" \
    "ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}" "$(image_of cs-server-next)"
printf '{"tag_name":"v9.9.9","body":"Bug fixes only."}\n' > "${FIX}/release.json"

# The channel word does not become a sidecar name, and a bad one is refused.
printf 'cs-server-next 27017 channel=main\n' > "${WORK}/units"
write_unit cs-server-next "ghcr.io/kevintcoughlin/cs-server:old@${OLD}"
CHANNEL=release run_update --dry-run
assert_contains "channel word alone overrides CHANNEL" "${output}" \
    "cs-server-next would set Image=ghcr.io/kevintcoughlin/cs-server:sha-${SHORT}@${NEW}"
assert_not_contains "channel word is not a unit" "${output}" "channel=main.container"
printf 'cs-server-next 27017 channel=nightly\n' > "${WORK}/units"
run_update --dry-run
[[ "${status}" -ne 0 ]] || fail "bad channel should fail: ${output}"
assert_contains "bad channel is named" "${output}" "bad channel"
CHANNEL=main

if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze calendar -- '*-*-* 04..07:15/20:00 America/Los_Angeles' >/dev/null
fi
assert_contains "workflow publishes the sha tag" \
    "$(sed -n '/tags: |/,/type=raw/p' "${ROOT}/.github/workflows/docker.yml")" \
    "type=sha,format=short,prefix=sha-"
assert_contains "workflow publishes the main branch tag" \
    "$(sed -n '/tags: |/,/type=raw/p' "${ROOT}/.github/workflows/docker.yml")" \
    "type=ref,event=branch"
move_wf=$(cat "${ROOT}/.github/workflows/movement.yml")
assert_contains "movement workflow publishes its own image" "${move_wf}" \
    "github.repository }}-movement"
assert_contains "movement workflow publishes the sha tag" "${move_wf}" \
    "type=sha,format=short,prefix=sha-"
assert_contains "movement workflow publishes the main branch tag" "${move_wf}" \
    "type=ref,event=branch"
assert_contains "movement workflow fetches the movement map list" "${move_wf}" \
    "scripts/movement-maps.sh"
assert_not_contains "movement workflow stays on Linux runners" "${move_wf}" "macos"
docker_full=$(cat "${ROOT}/.github/workflows/docker.yml")
for wf in docker.yml movement.yml; do
    steps=$(grep -c 'anchore/sbom-action@' "${ROOT}/.github/workflows/${wf}")
    off=$(grep -c 'upload-release-assets: false' "${ROOT}/.github/workflows/${wf}")
    assert_eq "${wf} does not upload SBOM release assets" "${steps}" "${off}"
    [[ "${steps}" -ge 1 ]] || fail "${wf} no longer generates an SBOM"
done
assert_contains "release job still attaches the main image SBOM" "${docker_full}" \
    "sbom.spdx.json"
assert_contains "release job can write the release" "${docker_full}" "contents: write"
assert_not_contains "movement publish stays contents read" "${move_wf}" "contents: write"
assert_contains "movement release tags never add :latest" "${move_wf}" "flavor: latest=false"
assert_contains "bootstrap documents the movement image line" \
    "$(cat "${ROOT}/ops/bootstrap-vps.sh")" \
    "cs-server-movement 27016 ghcr.io/kevintcoughlin/cs-server-movement cs-fastdl-movement"

maps=$(bash "${ROOT}/scripts/movement-maps.sh")
for cycle in mapcycle-climb.txt mapcycle-surf.txt mapcycle-movement.txt; do
    while IFS= read -r name; do
        [[ -z "${name}" || "${name}" == \;* || "${name}" == /* ]] && continue
        name=${name%%[[:space:]]*}
        grep -qx "${name}" <<< "${maps}" || fail "movement image missing ${name}"
    done < "${ROOT}/config/${cycle}"
done
while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    grep -q "^${name}"$'\t' "${ROOT}/maps/manifest.tsv" || fail "${name} is not pinned in maps/manifest.tsv"
done <<< "${maps}"
assert_not_contains "movement image leaves nipper maps out" "${maps}" "nipperhouse"

# Every build rolled out from :main keeps a local sha tag. :main is the only
# name a pulled build has, so without one the previous build has no name once
# the next is pulled.
IMG=ghcr.io/kevintcoughlin/cs-server
line_of() { { grep -n -F -x -- "$1" "${WORK}/podman.log" || true; } | head -1 | cut -d: -f1; }
pinned_unit() {
    printf '[Container]\nImage=%s\nContainerName=scoutzknivez\n' "$1" > "${QUAD}/scoutzknivez.container"
}
printf 'scoutzknivez 27015\n' > "${WORK}/units"
printf '{"sha":"%s","commit":{"message":"feat: roll the servers"}}\n' "${REV}" > "${FIX}/commit.json"
printf '{"check_runs":[{"name":"CI","status":"completed","conclusion":"success"}]}\n' > "${FIX}/checks.json"
printf '{"state":"success","statuses":[{"state":"success"}]}\n' > "${FIX}/status.json"
CHANNEL=main PLAYER_MODE=ok FAIL_PULL=0

# The running build is named before the pull moves :main, the new one after.
pinned_unit "${IMG}:sha-1111111@${OLD}"
# The new build's sha tag is already there from an earlier run, on this very
# build: that is not a conflict.
printf '%s\n%s\n' "${IMG}:sha-1111111@${OLD}" "${IMG}:sha-${SHORT}" > "${WORK}/local-images"
run_update --dry-run
[[ "${status}" -eq 0 ]] || fail "sha tags dry-run: ${output}"
tag_running=$(line_of "tag ${IMG}:sha-1111111@${OLD} ${IMG}:sha-1111111")
pulled=$(line_of "pull ${IMG}:main")
tag_new=$(line_of "tag ${IMG}:main ${IMG}:sha-${SHORT}")
[[ -n "${tag_running}" ]] || fail "the running build was not tagged: $(cat "${WORK}/podman.log")"
[[ -n "${pulled}" && -n "${tag_new}" ]] || fail "the pulled build was not tagged: $(cat "${WORK}/podman.log")"
((tag_running < pulled)) || fail "the running build was tagged after the pull moved :main"
((pulled < tag_new)) || fail "the new build was tagged before it was pulled"
assert_not_contains "no digest tag without a conflict" "$(cat "${WORK}/podman.log")" "sha-${SHORT}-"

# A pinned build that is not in the local store, and a pin that is not a sha
# pin, are left alone.
: > "${WORK}/local-images"
run_update --dry-run
assert_not_contains "a build that is not local is not tagged" "$(cat "${WORK}/podman.log")" \
    "tag ${IMG}:sha-1111111@"
unit_file
printf '%s\n' "${IMG}:old@${OLD}" > "${WORK}/local-images"
run_update --dry-run
assert_not_contains "a pin that is not a sha pin is not tagged" "$(cat "${WORK}/podman.log")" "tag ${IMG}:old"

# The same commit was rebuilt: same sha tag, another digest. The build that
# holds the tag gets one of its own before the tag moves.
HELD="sha256:0123456789ab$(printf 'b%.0s' {1..52})"
pinned_unit "${IMG}:sha-${SHORT}@${HELD}"
printf '%s\n%s\n' "${IMG}:sha-${SHORT}@${HELD}" "${IMG}:sha-${SHORT}" > "${WORK}/local-images"
FAKE_HELD_DIGEST="${HELD}" run_update --dry-run
[[ "${status}" -eq 0 ]] || fail "rebuilt commit dry-run: ${output}"
tag_held=$(line_of "tag ${IMG}:sha-${SHORT} ${IMG}:sha-${SHORT}-0123456789ab")
tag_new=$(line_of "tag ${IMG}:main ${IMG}:sha-${SHORT}")
[[ -n "${tag_held}" ]] || fail "the older build of the commit was left without a name: $(cat "${WORK}/podman.log")"
[[ -n "${tag_new}" ]] || fail "the rebuilt image was not tagged: $(cat "${WORK}/podman.log")"
((tag_held < tag_new)) || fail "the sha tag moved before the older build got its own"

# A tag that cannot be made is a warning, not a reason to skip the rollout.
unit_file
: > "${WORK}/local-images"
FAIL_TAG=1 run_update --dry-run
[[ "${status}" -eq 0 ]] || fail "a failed tag should not fail the run: ${output}"
assert_contains "a failed tag is logged" "${output}" "warning: could not tag ${IMG}:main as ${IMG}:sha-${SHORT}"
assert_contains "a failed tag does not stop the rollout" "${output}" "would set"
rm -f "${WORK}/local-images"

# An invalid companion unit name in update.units is rejected up front instead
# of leaking through process substitution in apply_image.
printf 'scoutzknivez 27015 %s ../bad-companion\n' "${IMG}" > "${WORK}/units"
unit_file
run_update --dry-run
[[ "${status}" -ne 0 ]] || fail "bad companion unit name should fail: ${output}"
assert_contains "bad companion unit name is reported" "${output}" "bad unit name"
assert_eq "bad companion unit name does not pull" "" "$(cat "${WORK}/podman.log")"

# A rewrite_image failure on a companion restores already-rewritten units in
# the same rollout so no unvalidated digest is left on disk.
printf 'cs-server-movement 27016 ghcr.io/kevintcoughlin/cs-server-movement cs-fastdl-movement\n' > "${WORK}/units"
write_unit cs-server-movement "ghcr.io/kevintcoughlin/cs-server-movement:old@${OLD}"
printf '[Container]\nContainerName=cs-fastdl-movement\n' > "${QUAD}/cs-fastdl-movement.container"
run_update --now
[[ "${status}" -ne 0 ]] || fail "missing Image= in companion should fail: ${output}"
assert_eq "primary unit restored after companion rewrite failure" \
    "ghcr.io/kevintcoughlin/cs-server-movement:old@${OLD}" "$(image_of cs-server-movement)"
assert_not_contains "no restart after partial rewrite failure" "$(cat "${WORK}/systemctl.log")" "restart"

# A missing unit file for a second primary sharing the same image restores
# the first primary's Quadlet file.
printf 'scoutzknivez 27015\ncs-server-extra 27018\n' > "${WORK}/units"
unit_file
rm -f "${QUAD}/cs-server-extra.container"
run_update --now
[[ "${status}" -ne 0 ]] || fail "missing second primary unit should fail: ${output}"
assert_eq "first primary restored after missing second unit" \
    "ghcr.io/kevintcoughlin/cs-server:old@${OLD}" "$(image_of scoutzknivez)"
assert_not_contains "no restart after missing second unit" "$(cat "${WORK}/systemctl.log")" "restart"

# A failed systemctl daemon-reload restores rewritten unit files on disk.
printf 'scoutzknivez 27015\n' > "${WORK}/units"
unit_file
FAIL_DAEMON_RELOAD=1 run_update --now
[[ "${status}" -ne 0 ]] || fail "failed daemon-reload should fail: ${output}"
assert_eq "unit restored after daemon-reload failure" \
    "ghcr.io/kevintcoughlin/cs-server:old@${OLD}" "$(image_of scoutzknivez)"
assert_not_contains "no restart after daemon-reload failure" "$(cat "${WORK}/systemctl.log")" "restart"

printf 'update tests passed\n'
