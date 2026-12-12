#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# cs-image-prune against a stubbed podman. No engine and no images.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
STUBS="${WORK}/stubs"
QUAD="${WORK}/quadlet"
LOCK="${WORK}/lock"
HOME_DIR="${WORK}/home"
mkdir -p "${STUBS}" "${QUAD}/scoutzknivez.container.d" "${HOME_DIR}"

NOW=1765401600
HOUR=3600
DAY=86400
GIB=1073741824
MIB=1048576
CUTOFF=$((NOW - 336 * HOUR))

python3 - "${WORK}/images.json" "${NOW}" "${DAY}" "${HOUR}" "${CUTOFF}" "${GIB}" "${MIB}" <<'PY'
import datetime
import json
import sys

path, now_s, day_s, hour_s, cutoff_s, gib_s, mib_s = sys.argv[1:8]
now, day, hour = int(now_s), int(day_s), int(hour_s)
cutoff, gib, mib = int(cutoff_s), int(gib_s), int(mib_s)


def hid(prefix):
    if len(prefix) != 12:
        raise SystemExit("prefix must be 12 hex chars: " + prefix)
    return prefix + ("0" * 52)


def image(prefix, tags, created, size, digest_hex, created_at=False):
    body = {
        "Id": "sha256:" + hid(prefix),
        "RepoTags": tags,
        "RepoDigests": [],
        "Size": size,
    }
    if digest_hex:
        repo = tags[0].rsplit(":", 1)[0]
        body["RepoDigests"] = [repo + "@sha256:" + digest_hex]
    if created_at:
        stamp = datetime.datetime.fromtimestamp(
            created, datetime.timezone.utc
        ).strftime("%Y-%m-%d %H:%M:%S +0000 UTC")
        body["CreatedAt"] = stamp
    else:
        body["Created"] = created
    return body


def dangling(prefix, created, size):
    return {
        "Id": "sha256:" + hid(prefix),
        "RepoTags": None,
        "Created": created,
        "Size": size,
        "Dangling": True,
    }


images = [
    image(
        "aaaaaaaaaaaa",
        [
            "ghcr.io/kevintcoughlin/cs-server:1.6.0",
            "ghcr.io/kevintcoughlin/cs-server:sha-1111111",
        ],
        now - day,
        gib,
        "a" * 64,
    ),
    image(
        "bbbbbbbbbbbb",
        ["ghcr.io/kevintcoughlin/cs-server:1.5.0"],
        now - 30 * day,
        gib,
        "b" * 64,
    ),
    image(
        "cccccccccccc",
        ["ghcr.io/kevintcoughlin/cs-server:1.4.0"],
        now - 60 * day,
        gib,
        "c" * 64,
    ),
    image(
        "dddddddddddd",
        ["ghcr.io/kevintcoughlin/cs-server:sha-2222222"],
        now - 20 * day,
        gib,
        "d" * 64,
        created_at=True,
    ),
    image(
        "eeeeeeeeeeee",
        ["ghcr.io/kevintcoughlin/cs-server:sha-3333333"],
        now - 2 * day,
        gib,
        "e" * 64,
    ),
    image(
        "ffffffffffff",
        ["localhost/cs-server:winter-2026"],
        now - 90 * day,
        gib,
        "",
    ),
    image(
        "111111111111",
        ["ghcr.io/kevintcoughlin/cs-server:sha-4444444"],
        now - 40 * day,
        gib,
        "1" * 64,
    ),
    image(
        "222222222222",
        [
            "ghcr.io/kevintcoughlin/cs-server-movement:3.0.0",
            "ghcr.io/kevintcoughlin/cs-server-movement:sha-5555555",
        ],
        now - 3 * day,
        gib,
        "2" * 64,
    ),
    image(
        "666666666666",
        ["ghcr.io/kevintcoughlin/cs-server-movement:2.1.0"],
        now - 40 * day,
        gib,
        "6" * 64,
    ),
    image(
        "777777777777",
        ["ghcr.io/kevintcoughlin/cs-server-movement:2.0.0"],
        now - 80 * day,
        gib,
        "7" * 64,
    ),
    image(
        "444444444444",
        ["ghcr.io/kevintcoughlin/cs-server:1.6"],
        now - 50 * day,
        gib,
        "4" * 64,
    ),
    image(
        "555555555555",
        ["ghcr.io/kevintcoughlin/cs-server:1"],
        now - 50 * day,
        gib,
        "5" * 64,
    ),
    image(
        "888888888888",
        ["ghcr.io/kevintcoughlin/cs-server:sha-dropin88"],
        now - 40 * day,
        gib,
        "8" * 64,
    ),
    image(
        "999999999998",
        ["ghcr.io/kevintcoughlin/cs-server:sha-digest99"],
        now - 40 * day,
        gib,
        "9" * 64,
    ),
    image(
        "000000000001",
        ["ghcr.io/kevintcoughlin/cs-server:sha-boundkeep"],
        cutoff,
        gib,
        "0" * 63 + "1",
    ),
    image(
        "000000000002",
        ["ghcr.io/kevintcoughlin/cs-server:sha-bounddrop"],
        cutoff - 1,
        gib,
        "0" * 63 + "2",
    ),
    image(
        "abcdabcdabcd",
        ["ghcr.io/kevintcoughlin/cs-server-extra:4.1.0"],
        now - 40 * day,
        gib,
        "ab" * 32,
    ),
    image(
        "abcabcabcabc",
        ["ghcr.io/kevintcoughlin/cs-server-extra:4.0.0"],
        now - 40 * day,
        gib,
        "ac" * 32,
    ),
    dangling("333333333333", now - hour, mib),
]
with open(path, "w", encoding="utf-8") as fh:
    json.dump(images, fh)
PY

cat > "${QUAD}/scoutzknivez.container" <<EOF
[Container]
Image=ghcr.io/kevintcoughlin/cs-server:sha-1111111@sha256:$(printf 'a%.0s' {1..64})
ContainerName=scoutzknivez
EOF
cat > "${QUAD}/movement.container" <<'EOF'
[Container]
Image=ghcr.io/kevintcoughlin/cs-server-movement:3.0.0
ContainerName=cs-server-movement
EOF
cat > "${QUAD}/digest-only.container" <<EOF
[Container]
Image=ghcr.io/kevintcoughlin/cs-server@sha256:$(printf '9%.0s' {1..64})
EOF
cat > "${QUAD}/scoutzknivez.container.d/10-extra.conf" <<'EOF'
[Container]
Image=ghcr.io/kevintcoughlin/cs-server:sha-dropin88
EOF

printf '%s\n' 'ghcr.io/kevintcoughlin/cs-server:1.6.0|aaaaaaaaaaaa' > "${WORK}/ps-running.txt"
cat "${WORK}/ps-running.txt" > "${WORK}/ps-all.txt"
printf '%s\n' 'ghcr.io/kevintcoughlin/cs-server:sha-4444444|111111111111' >> "${WORK}/ps-all.txt"

cat > "${STUBS}/podman" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${PODMAN_LOG}"
if [[ "$1" == "images" && "$*" == *"--filter digest="* ]]; then
    # Real podman finds an image by the digest of the index it was pulled
    # as, although the listing of an untagged image no longer shows it.
    all="$*"
    digest="${all#*--filter digest=}"
    digest="${digest%% *}"
    if [[ "${STUB_FAIL:-}" == "digest" ]]; then
        printf 'Error: stub digest lookup failure\n' >&2
        exit 125
    fi
    if [[ -f "${INDEX_DIGESTS:-}" ]]; then
        awk -v d="${digest}" '$1 == d { print $2 }' "${INDEX_DIGESTS}"
    fi
    exit 0
fi
if [[ "$1" == "images" ]]; then
    if [[ "${STUB_FAIL:-}" == "images" ]]; then
        # Half a listing, then an error: the plan must not be built from it.
        head -c 200 "${IMAGES_JSON}"
        printf 'Error: stub images failure\n' >&2
        exit 125
    fi
    cat "${IMAGES_JSON}"
    exit 0
fi
if [[ "$1" == "ps" ]]; then
    if [[ "${STUB_FAIL:-}" == "ps" ]]; then
        printf 'Error: stub ps failure\n' >&2
        exit 125
    fi
    if [[ "$*" == *" -a"* || "$*" == *" --all"* ]]; then
        cat "${PS_ALL}"
    else
        cat "${PS_RUNNING}"
    fi
    exit 0
fi
if [[ "$1" == "image" && "$2" == "prune" ]]; then
    if [[ "$*" == *" -a"* || "$*" == *" --all"* ]]; then
        printf 'refusing podman image prune -a\n' >&2
        exit 1
    fi
    printf 'Total reclaimed space: 1MB\n'
    exit 0
fi
if [[ "$1" == "untag" ]]; then
    if [[ "${STUB_FAIL:-}" == "untag" ]]; then
        printf 'Error: stub untag failure\n' >&2
        exit 125
    fi
    exit 0
fi
if [[ "$1" == "tag" ]]; then
    exit 0
fi
if [[ "$1" == "rmi" ]]; then
    printf '%s\n' "$*" >> "${RMI_LOG}"
    # Real podman refuses to remove an Id that still has two names
    # (containers/common libimage, removeRecursive).
    id="${*: -1}"
    if [[ "${STUB_FAIL:-}" == "rmi:${id}" ]]; then
        printf 'Error: image is in use by a container\n' >&2
        exit 2
    fi
    if grep -qxF "${id}" "${TWO_NAME_IDS}" 2>/dev/null &&
        ! grep -q "^untag -- ${id} " "${PODMAN_LOG}"; then
        printf 'Error: unable to delete image "%s" by digest with more than one tag: please force removal\n' "${id}" >&2
        exit 125
    fi
    exit 0
fi
printf 'unexpected podman: %s\n' "$*" >&2
exit 1
EOF
chmod +x "${STUBS}/podman"

IMAGES_FILE="${WORK}/images.json"
PS_ALL_FILE="${WORK}/ps-all.txt"
PS_RUNNING_FILE="${WORK}/ps-running.txt"

run_prune() {
    local -a extra=("$@")
    : > "${WORK}/podman.log"
    : > "${WORK}/rmi.log"
    set +e
    output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${HOME_DIR}" \
        PODMAN_LOG="${WORK}/podman.log" RMI_LOG="${WORK}/rmi.log" \
        IMAGES_JSON="${IMAGES_FILE}" TWO_NAME_IDS="${WORK}/two-name-ids" \
        INDEX_DIGESTS="${WORK}/index-digests" \
        STUB_FAIL="${STUB_FAIL:-}" \
        PS_ALL="${PS_ALL_FILE}" PS_RUNNING="${PS_RUNNING_FILE}" \
        CS_QUADLET_DIR="${QUAD}" CS_PRUNE_CONFIG_DIRS="" \
        CS_UPDATE_STATE_DIR="${WORK}/update-state" \
        CS_PRUNE_NOW="${NOW}" CS_MAINTENANCE_LOCK="${LOCK}" \
        CS_PRUNE_UNTIL_HOURS="${CS_PRUNE_UNTIL_HOURS:-336}" \
        CS_PRUNE_LOCK_WAIT="${CS_PRUNE_LOCK_WAIT:-1}" \
        bash "${ROOT}/ops/cs-image-prune" "${extra[@]}" 2>&1)
    status=$?
    set -e
}

run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "dry-run: ${output}"
assert_contains "dry-run names the dangling prune" "${output}" "would run: podman image prune -f"
assert_contains "dry-run lists the dangling image" "${output}" "would remove dangling sha256:333333333333"
assert_contains "dry-run removes the old release" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:1.4.0"
assert_contains "dry-run removes the old sha tag" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:sha-2222222"
assert_contains "dry-run removes the old movement release" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server-movement:2.0.0"
assert_contains "dry-run removes the floating minor tag" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:1.6 "
assert_contains "dry-run removes the floating major tag" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:1 "
assert_contains "dry-run removes the image one second past the cutoff" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:sha-bounddrop"
assert_contains "dry-run removes the older extra release" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server-extra:4.0.0"
assert_contains "dry-run reports the space" "${output}" "would free 7.00 GiB"
assert_contains "dry-run keeps the running release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:1.6.0 (container)"
assert_contains "dry-run keeps the previous release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:1.5.0 (newest previous release)"
assert_contains "dry-run keeps the previous movement release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server-movement:2.1.0 (newest previous release)"
assert_contains "dry-run keeps the newest unused release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server-extra:4.1.0 (newest release)"
assert_contains "dry-run keeps the local build" "${output}" \
    "keep localhost/cs-server:winter-2026 (local build)"
assert_contains "dry-run keeps a stopped container's image" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-4444444 (container)"
assert_contains "dry-run keeps the quadlet image" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server-movement:3.0.0 (quadlet)"
assert_contains "dry-run keeps a digest pin with no tag in the unit" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-digest99 (quadlet)"
assert_contains "dry-run keeps a drop-in reference" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-dropin88 (quadlet)"
assert_contains "dry-run keeps a young sha tag" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-3333333 (not older than 14 days)"
assert_contains "dry-run keeps an image created exactly 336h ago" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-boundkeep (not older than 14 days)"
assert_not_contains "dry-run does not remove the previous release" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:1.5.0"
assert_not_contains "dry-run does not remove the running release" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:1.6.0"
assert_not_contains "dry-run does not remove the local build" "${output}" \
    "would remove localhost/cs-server:winter-2026"
assert_not_contains "dry-run does not call rmi" "$(cat "${WORK}/rmi.log")" "rmi"
assert_not_contains "dry-run does not prune" "$(cat "${WORK}/podman.log")" "prune"
assert_contains "dry-run lists every container" "$(cat "${WORK}/podman.log")" "ps -a "

run_prune
[[ "${status}" -eq 0 ]] || fail "prune: ${output}"
assert_contains "prune runs dangling removal" "${output}" "running: podman image prune -f"
assert_contains "prune logs the dangling image" "${output}" "removed dangling sha256:333333333333"
assert_contains "prune logs the old release" "${output}" \
    "removed ghcr.io/kevintcoughlin/cs-server:1.4.0"
assert_contains "prune logs the space freed" "${output}" "freed 7.00 GiB"
grep -qx 'image prune -f' "${WORK}/podman.log" || fail "prune did not run exactly 'podman image prune -f': $(cat "${WORK}/podman.log")"
assert_not_contains "prune does not use prune -a" "$(cat "${WORK}/podman.log")" "image prune -a"
rmi_log=$(cat "${WORK}/rmi.log")
rmi_count=$(grep -c '^rmi ' "${WORK}/rmi.log")
assert_eq "seven tagged images are deleted" "7" "${rmi_count}"
assert_contains "rmi deletes 1.4.0" "${rmi_log}" "sha256:cccccccccccc"
assert_contains "rmi deletes the old sha tag" "${rmi_log}" "sha256:dddddddddddd"
assert_contains "rmi deletes movement 2.0.0" "${rmi_log}" "sha256:777777777777"
assert_not_contains "rmi keeps 1.5.0" "${rmi_log}" "sha256:bbbbbbbbbbbb"
assert_not_contains "rmi keeps 1.6.0" "${rmi_log}" "sha256:aaaaaaaaaaaa"
assert_not_contains "rmi keeps the local build" "${rmi_log}" "sha256:ffffffffffff"
assert_not_contains "rmi keeps the stopped container" "${rmi_log}" "sha256:111111111111"
assert_not_contains "rmi keeps the quadlet image" "${rmi_log}" "sha256:222222222222"
assert_not_contains "rmi keeps the digest pin" "${rmi_log}" "sha256:999999999998"
assert_not_contains "rmi keeps the drop-in" "${rmi_log}" "sha256:888888888888"
assert_not_contains "rmi keeps the young sha tag" "${rmi_log}" "sha256:eeeeeeeeeeee"
assert_not_contains "rmi keeps the newest extra release" "${rmi_log}" "sha256:abcdabcdabcd"

# A podman that fails must fail the unit, and must not delete from a partial
# listing or without the container list.
for broken in images ps; do
    STUB_FAIL="${broken}" run_prune
    [[ "${status}" -ne 0 ]] || fail "a failing podman ${broken} should fail the run: ${output}"
    assert_contains "a failing podman ${broken} is named" "${output}" "error: podman ${broken} failed"
    assert_not_contains "a failing podman ${broken} prunes nothing" "$(cat "${WORK}/podman.log")" "prune"
    assert_not_contains "a failing podman ${broken} removes nothing" "$(cat "${WORK}/podman.log")" "rmi"
done
# So must a failing lookup of a pinned digest: without it an untagged image
# cannot be matched to the unit or rollback file that pins it.
STUB_FAIL="digest" run_prune
[[ "${status}" -ne 0 ]] || fail "a failing digest lookup should fail the run: ${output}"
assert_contains "a failing digest lookup is named" "${output}" "error: podman images --filter digest="
assert_not_contains "a failing digest lookup prunes nothing" "$(cat "${WORK}/podman.log")" "prune"
assert_not_contains "a failing digest lookup removes nothing" "$(cat "${WORK}/podman.log")" "rmi"
# One refused removal fails the unit; the other removals still happen.
STUB_FAIL="rmi:sha256:cccccccccccc$(printf '0%.0s' {1..52})" run_prune
[[ "${status}" -ne 0 ]] || fail "a refused rmi should fail the run: ${output}"
assert_contains "a refused rmi is named" "${output}" \
    "error: could not remove ghcr.io/kevintcoughlin/cs-server:1.4.0"
assert_eq "the other six images are still removed" "6" "$(grep -c '^removed ghcr.io' <<< "${output}")"
assert_contains "a refused rmi is not counted as freed" "${output}" "freed 6.00 GiB"

CS_PRUNE_UNTIL_HOURS=72 run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "72h dry-run: ${output}"
assert_contains "the keep reason names a cutoff in days" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-3333333 (not older than 3 days)"
CS_PRUNE_UNTIL_HOURS=50 run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "50h dry-run: ${output}"
assert_contains "the keep reason names a cutoff in hours" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:sha-3333333 (not older than 50h)"

# The listing real podman prints (5.4 and 6.2): a bare hex Id, no RepoTags,
# every name in Names, and one row per tag for an image with two tags.
FIRST_IMAGES="${IMAGES_FILE}"
FIRST_PS_ALL="${PS_ALL_FILE}"
FIRST_QUAD="${QUAD}"
IMAGES_FILE="${WORK}/rows.json"
PS_ALL_FILE="${WORK}/rows-ps.txt"
QUAD="${WORK}/rows-quadlet"
mkdir -p "${QUAD}"
python3 - "${IMAGES_FILE}" "${NOW}" "${DAY}" "${GIB}" <<'PY'
import json
import sys

path, now_s, day_s, gib_s = sys.argv[1:5]
now, day, gib = int(now_s), int(day_s), int(gib_s)
repo = "ghcr.io/kevintcoughlin/cs-server"


def rows(char, names, age_days, containers=0):
    digest = "sha256:" + (char * 64)[:63] + "d"
    base = {
        "Id": (char * 64)[:64],
        "ParentId": "",
        "RepoDigests": sorted({n.split("@")[0].rsplit(":", 1)[0] + "@" + digest for n in names}),
        "Size": gib,
        "Containers": containers,
        "Digest": digest,
        "Created": now - age_days * day,
        "CreatedAt": "",
    }
    if not names:
        return [dict(base, Dangling=True, Repository="<none>", Tag="<none>")]
    base["Names"] = names
    tagged = [n for n in names if "@" not in n]
    if not tagged:
        return [dict(base, Repository=names[0].split("@")[0], Tag="<none>")]
    out = []
    for name in tagged:
        name_repo, tag = name.rsplit(":", 1)
        out.append(dict(base, Repository=name_repo, Tag=tag))
    return out


listing = []
listing += rows("a", [repo + ":1.6.0"], 5)
listing += rows("b", [repo + ":1.5.0"], 30)
listing += rows("c", [repo + ":latest", repo + ":1.4.0"], 60)
# Pulled by digest: the only name is repo@sha256:..., and podman shows no tag.
listing += rows("d", ["docker.io/library/debian@sha256:" + "9" * 64], 40)
listing += rows("e", [repo + "@sha256:" + "e" * 63 + "d"], 20)
# :main moved on while a server still runs this build: no name, one container.
listing += rows("f", [], 20)
# Named only by unit files that are reached through a symlink.
listing += rows("3", ["ghcr.io/example/sidecar:2"], 40)
listing += rows("4", ["ghcr.io/example/proxy:1"], 40)
# Named by a unit with no tag, by a Docker Hub short name, and by a short Id.
listing += rows("5", ["ghcr.io/example/fastdl:latest"], 40)
listing += rows("6", ["docker.io/library/caddy:2"], 40)
listing += rows("7", ["docker.io/library/nginx:latest"], 40)
listing += rows("8", ["quay.io/example/tool:1"], 40)
# Not named: the units use another tag and another build of this repository.
listing += rows("9", ["ghcr.io/example/other:latest"], 40)
# Held by a build container: counted in the listing, absent from podman ps -a.
listing += rows("a1", [], 3, containers=1)
listing += rows("b2", ["ghcr.io/example/builder:1"], 40, containers=1)
# The build the last rollout replaced. cs-server-update pulled it as :main and
# never gave it another tag, so it has no name now. Nothing runs it.
listing += rows("c3", [], 9)
listing += rows("1", [], 3)
listing += rows("2", [], 3)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(listing, fh, indent=4)
PY
printf '%s\n' 'ghcr.io/kevintcoughlin/cs-server:1.6.0|aaaaaaaaaaaa' > "${PS_ALL_FILE}"
printf 'ghcr.io/kevintcoughlin/cs-server@sha256:%sd|ffffffffffff\n' \
    "$(printf 'f%.0s' {1..63})" >> "${PS_ALL_FILE}"
printf '[Container]\nImage=ghcr.io/kevintcoughlin/cs-server:sha-eeeeeee@sha256:%sd\n' \
    "$(printf 'e%.0s' {1..63})" > "${QUAD}/stopped.container"
mkdir -p "${WORK}/units-elsewhere/more"
printf '[Container]\nImage=ghcr.io/example/sidecar:2\n' > "${WORK}/units-elsewhere/sidecar.container"
printf '[Container]\nImage=ghcr.io/example/proxy:1\n' > "${WORK}/units-elsewhere/more/proxy.container"
ln -s "${WORK}/units-elsewhere/sidecar.container" "${QUAD}/sidecar.container"
ln -s "${WORK}/units-elsewhere/more" "${QUAD}/more"
printf '[Container]\nImage=ghcr.io/example/fastdl\n' > "${QUAD}/fastdl.container"
printf '[Container]\nImage=caddy:2\n' > "${QUAD}/caddy.container"
printf '[Container]\nImage=nginx\n' > "${QUAD}/nginx.container"
printf '[Container]\nImage=888888888888\n' > "${QUAD}/tool.container"
printf '[Container]\nImage=ghcr.io/example/other:2\n' > "${QUAD}/other.container"
printf '[Container]\nImage=ghcr.io/example/other@sha256:%s\n' \
    "$(printf '0%.0s' {1..64})" > "${QUAD}/other-pinned.container"

run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "rows dry-run: ${output}"
assert_contains "a symlinked unit file still names its image" "${output}" \
    "keep ghcr.io/example/sidecar:2 (quadlet)"
assert_contains "a symlinked unit directory still names its image" "${output}" \
    "keep ghcr.io/example/proxy:1 (quadlet)"
assert_contains "Image= with no tag names :latest" "${output}" \
    "keep ghcr.io/example/fastdl:latest (quadlet)"
assert_contains "a Docker Hub short name names the stored image" "${output}" \
    "keep docker.io/library/caddy:2 (quadlet)"
assert_contains "a Docker Hub short name with no tag names :latest" "${output}" \
    "keep docker.io/library/nginx:latest (quadlet)"
assert_contains "Image= with a short Id names the image" "${output}" \
    "keep quay.io/example/tool:1 (quadlet)"
assert_contains "another tag or another digest does not name :latest" "${output}" \
    "would remove ghcr.io/example/other:latest"
assert_eq "an image with two tags is planned once" "1" \
    "$(grep -c 'would remove .*cs-server:1.4.0' <<< "${output}")"
assert_contains "an image with two tags names both" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:latest, ghcr.io/kevintcoughlin/cs-server:1.4.0 (sha256:cccccccccccc"
assert_contains "an image with two tags is counted once" "${output}" "would free 6.00 GiB"
assert_contains "an untagged image a container uses is kept" "${output}" \
    "keep sha256:ffffffffffff"
assert_not_contains "an untagged image a container uses is not reported as removed" "${output}" \
    "would remove dangling sha256:ffffffffffff"
assert_contains "an unused untagged image goes" "${output}" "would remove dangling sha256:111111111111"
assert_contains "an untagged image with a container in the listing is kept" "${output}" \
    "keep sha256:a1a1a1a1a1a1"
assert_contains "a tagged image with a container in the listing is kept" "${output}" \
    "keep ghcr.io/example/builder:1 (container)"
assert_contains "a digest-only name is printed as stored" "${output}" \
    "would remove docker.io/library/debian@sha256:9999"
assert_not_contains "a digest-only name is not called latest" "${output}" "debian:latest"
assert_contains "a digest-only name pinned by a stopped unit stays" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server@sha256:eeee"
assert_contains "the stopped unit's pin is the reason" "${output}" "d (quadlet)"
assert_contains "rows keep the running release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:1.6.0 (container)"
assert_contains "rows keep the previous release" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:1.5.0 (newest previous release)"

printf 'sha256:%s\n' "$(printf 'c%.0s' {1..64})" > "${WORK}/two-name-ids"
run_prune
[[ "${status}" -eq 0 ]] || fail "rows prune: ${output}"
assert_contains "an image with two tags is removed" "${output}" \
    "removed ghcr.io/kevintcoughlin/cs-server:latest, ghcr.io/kevintcoughlin/cs-server:1.4.0 (sha256:cccccccccccc"
assert_eq "only the image with two tags is untagged" "1" "$(grep -c '^untag ' "${WORK}/podman.log")"
assert_contains "the extra name comes off by Id before the removal" "$(cat "${WORK}/podman.log")" \
    "untag -- sha256:$(printf 'c%.0s' {1..64}) ghcr.io/kevintcoughlin/cs-server:1.4.0"
assert_not_contains "rmi is never forced" "$(cat "${WORK}/podman.log")" "rmi -f"
assert_not_contains "rmi is never forced (long flag)" "$(cat "${WORK}/podman.log")" "--force"
assert_eq "an image with two tags is deleted once" "1" \
    "$(grep -c '^rmi -- sha256:cccccccccccc' "${WORK}/rmi.log")"
assert_contains "rows prune counts the image once" "${output}" "freed 6.00 GiB"
assert_not_contains "rows prune does not claim the image a container uses" "${output}" \
    "removed dangling sha256:ffffffffffff"
assert_not_contains "rows prune keeps the digest pin" "$(cat "${WORK}/rmi.log")" "sha256:eeeeeeeeeeee"

# The extra name cannot be taken off: the image is not removed, and the run fails.
STUB_FAIL=untag run_prune
[[ "${status}" -ne 0 ]] || fail "a failed untag should fail the run: ${output}"
assert_contains "a failed untag is named" "${output}" "error: could not untag ghcr.io/kevintcoughlin/cs-server:latest"
assert_not_contains "an image that kept two names is not removed" "$(cat "${WORK}/rmi.log")" "sha256:cccccccccccc"
# The removal is refused after the extra name came off (a container was
# created meanwhile): the image gets the name back.
STUB_FAIL="rmi:sha256:$(printf 'c%.0s' {1..64})" run_prune
[[ "${status}" -ne 0 ]] || fail "a refused rmi after untag should fail the run: ${output}"
assert_contains "the name taken off is put back" "$(cat "${WORK}/podman.log")" \
    "tag sha256:$(printf 'c%.0s' {1..64}) ghcr.io/kevintcoughlin/cs-server:1.4.0"

# A swap file beside the unit files holds a NUL byte. The scan must still
# find the digest a unit pins (checked by the pinned-image cases below).
printf 'b0VIM\0swap\n' > "${QUAD}/.held.container.swp"

# A stopped unit still pins the untagged build 1111 by digest. Quadlet
# containers are removed on stop, so the unit file is the only thing naming it.
# The pin holds the digest of the index (…e here). The listing of an untagged
# image has only the platform manifest's digest (…d), so the two never match;
# podman's digest filter is what connects them.
printf '[Container]\nImage=ghcr.io/kevintcoughlin/cs-server:sha-1111111@sha256:%se\n' \
    "$(printf '1%.0s' {1..63})" > "${QUAD}/held.container"
printf 'sha256:%se sha256:%s\n' "$(printf '1%.0s' {1..63})" "$(printf '1%.0s' {1..64})" \
    > "${WORK}/index-digests"
run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "pinned untagged dry-run: ${output}"
assert_contains "a pinned untagged image is kept" "${output}" "keep sha256:111111111111"
assert_contains "the pin is the reason" "${output}" "1111 (quadlet)"
assert_contains "the blanket prune is named as skipped" "${output}" "not running podman image prune -f"
assert_not_contains "the blanket prune is not planned" "${output}" "would run: podman image prune -f"
assert_contains "another untagged image still goes" "${output}" "would remove untagged (sha256:222222222222"
assert_contains "the pinned image is not counted" "${output}" "would free 5.00 GiB"
run_prune
[[ "${status}" -eq 0 ]] || fail "pinned untagged prune: ${output}"
assert_eq "podman image prune is not run over a pinned untagged image" "0" \
    "$(grep -c '^image prune' "${WORK}/podman.log" || true)"
assert_contains "the other untagged image is removed by Id" "$(cat "${WORK}/rmi.log")" \
    "rmi -- sha256:222222222222"
assert_not_contains "the pinned untagged image is not removed" "$(cat "${WORK}/rmi.log")" \
    "sha256:111111111111"
assert_not_contains "the in-use untagged image is not removed" "$(cat "${WORK}/rmi.log")" \
    "sha256:ffffffffffff"
assert_eq "an untagged image is never untagged" "1" "$(grep -c '^untag ' "${WORK}/podman.log")"

# After a rollout on the main channel: the unit file names the new build, and
# only cs-server-update's rollback file names the one it replaced.
rm "${QUAD}/held.container"
mkdir -p "${WORK}/update-state/http"
printf 'ghcr.io/kevintcoughlin/cs-server:sha-c3c3c3c@sha256:%sce\n' \
    "$(printf 'c3%.0s' {1..31})" > "${WORK}/update-state/scoutzknivez.image"
printf 'sha256:%sce sha256:%s\n' "$(printf 'c3%.0s' {1..31})" "$(printf 'c3%.0s' {1..32})" \
    > "${WORK}/index-digests"
# A cached API body is not a rollback file, whatever it mentions.
printf '{"sha": "sha256:%sd"}\n' "$(printf '2%.0s' {1..63})" > "${WORK}/update-state/http/commit.body"
run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "rollback file dry-run: ${output}"
assert_contains "the build a rollback file names is kept" "${output}" "keep sha256:c3c3c3c3c3c3"
assert_contains "the rollback file is the reason" "${output}" "c3 (rollback)"
assert_contains "the blanket prune is skipped for a rollback image" "${output}" \
    "not running podman image prune -f"
assert_contains "an untagged image no file names goes by Id" "${output}" \
    "would remove untagged (sha256:111111111111"
assert_contains "the http cache does not keep an image" "${output}" \
    "would remove untagged (sha256:222222222222"
assert_contains "the rollback image is not counted" "${output}" "would free 5.00 GiB"
run_prune
[[ "${status}" -eq 0 ]] || fail "rollback file prune: ${output}"
assert_eq "podman image prune is not run over a rollback image" "0" \
    "$(grep -c '^image prune' "${WORK}/podman.log" || true)"
assert_not_contains "the rollback image is not removed" "$(cat "${WORK}/rmi.log")" \
    "sha256:c3c3c3c3c3c3"
assert_contains "the unnamed untagged images are removed by Id" "$(cat "${WORK}/rmi.log")" \
    "rmi -- sha256:111111111111"
# A rollback file can also name a build that still has a tag.
printf 'ghcr.io/kevintcoughlin/cs-server:1.4.0\n' > "${WORK}/update-state/old.image"
run_prune --dry-run
[[ "${status}" -eq 0 ]] || fail "named rollback dry-run: ${output}"
assert_contains "a tagged build a rollback file names is kept" "${output}" \
    "keep ghcr.io/kevintcoughlin/cs-server:1.4.0 (rollback)"
assert_not_contains "a tagged rollback build is not planned for removal" "${output}" \
    "would remove ghcr.io/kevintcoughlin/cs-server:latest, ghcr.io/kevintcoughlin/cs-server:1.4.0"
rm -r "${WORK}/update-state" "${QUAD}/.held.container.swp"

IMAGES_FILE="${FIRST_IMAGES}"
PS_ALL_FILE="${FIRST_PS_ALL}"
QUAD="${FIRST_QUAD}"

exec 8>>"${LOCK}"
/usr/bin/flock -n 8
run_prune
/usr/bin/flock -u 8
exec 8>&-
assert_contains "a busy lock is waited for" "${output}" "another maintenance job is running; waiting up to 1s"
assert_contains "a lock that stays busy skips the run" "${output}" \
    "another maintenance job is still running after 1s; not pruning"
[[ "${status}" -eq 0 ]] || fail "lock contention should not fail the timer: ${output}"
[[ ! -s "${WORK}/podman.log" ]] || fail "lock contention still called podman: $(cat "${WORK}/podman.log")"

# The other job finishes inside the wait: the prune runs after it.
/usr/bin/flock "${LOCK}" -c 'sleep 2' &
lock_holder=$!
for _ in $(seq 1 50); do
    /usr/bin/flock -n "${LOCK}" -c true || break
    sleep 0.1
done
CS_PRUNE_LOCK_WAIT=30 run_prune
wait "${lock_holder}"
[[ "${status}" -eq 0 ]] || fail "prune after a released lock: ${output}"
assert_contains "the wait is logged" "${output}" "another maintenance job is running; waiting up to 30s"
assert_not_contains "a released lock does not skip the run" "${output}" "not pruning"
assert_contains "the prune runs once the lock is free" "$(cat "${WORK}/podman.log")" "images --format json"
CS_PRUNE_LOCK_WAIT=soon run_prune
[[ "${status}" -ne 0 ]] || fail "a bad CS_PRUNE_LOCK_WAIT should fail: ${output}"
assert_contains "a bad lock wait is named" "${output}" "error: invalid CS_PRUNE_LOCK_WAIT"

output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${HOME_DIR}" \
    bash "${ROOT}/ops/cs-image-prune" --help 2>&1)
status=$?
[[ "${status}" -eq 0 ]] || fail "help: ${output}"
assert_contains "help mentions dry-run" "${output}" "--dry-run"

output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${HOME_DIR}" \
    bash "${ROOT}/ops/cs-image-prune" --nope 2>&1) && status=0 || status=$?
[[ "${status}" -ne 0 ]] || fail "unknown option should fail: ${output}"
assert_contains "unknown option is named" "${output}" "unknown option"

CS_PRUNE_UNTIL_HOURS=0
output=$(env -i PATH="${STUBS}:/usr/bin:/bin" HOME="${HOME_DIR}" \
    CS_PRUNE_UNTIL_HOURS=0 \
    bash "${ROOT}/ops/cs-image-prune" --dry-run 2>&1) && status=0 || status=$?
[[ "${status}" -ne 0 ]] || fail "until 0 should fail: ${output}"
assert_contains "until 0 is rejected" "${output}" "invalid CS_PRUNE_UNTIL_HOURS"
unset CS_PRUNE_UNTIL_HOURS

service=$(cat "${ROOT}/ops/systemd/cs-image-prune.service")
timer=$(cat "${ROOT}/ops/systemd/cs-image-prune.timer")
assert_contains "service runs the prune" "${service}" "ExecStart=%h/.local/bin/cs-image-prune"
assert_contains "service is a oneshot" "${service}" "Type=oneshot"
assert_contains "service is nice" "${service}" "Nice=10"
assert_contains "service journal name" "${service}" "SyslogIdentifier=cs-image-prune"
assert_eq "service is a user unit" "0" "$(grep -c '^User=' "${ROOT}/ops/systemd/cs-image-prune.service" || true)"
assert_contains "timer is Sunday morning Pacific" "${timer}" \
    "OnCalendar=Sun *-*-* 05:30:00 America/Los_Angeles"
assert_contains "timer survives a missed Sunday" "${timer}" "Persistent=true"
assert_contains "timer delays off the minute" "${timer}" "RandomizedDelaySec=15min"
assert_contains "timer starts the prune service" "${timer}" "Unit=cs-image-prune.service"
assert_contains "timer installs for the user" "${timer}" "WantedBy=timers.target"
if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze calendar -- 'Sun *-*-* 05:30:00 America/Los_Angeles' >/dev/null
fi

boot=$(cat "${ROOT}/ops/bootstrap-vps.sh")
assert_contains "bootstrap installs the prune script" "${boot}" \
    ".local/bin/cs-image-prune"
assert_contains "bootstrap enables the prune timer" "${boot}" \
    "user_systemctl enable --now cs-image-prune.timer"
assert_contains "bootstrap reports the prune in the plan" "${boot}" \
    "Image prune: cs-image-prune.timer, Sundays 05:30 America/Los_Angeles"
assert_contains "bootstrap turns the prune off with the rollout" "${boot}" \
    "Image prune: off (CS_UPDATE=0)"

DEBIAN13="${WORK}/os-release"
BASH_BIN=$(command -v bash)
printf 'ID=debian\nVERSION_ID="13"\n' > "${DEBIAN13}"
set +e
output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
status=$?
set -e
[[ "${status}" -eq 0 ]] || fail "bootstrap dry-run: ${output}"
assert_contains "plan names the weekly prune" "${output}" \
    "Image prune: cs-image-prune.timer, Sundays 05:30 America/Los_Angeles, dangling images and unused registry images older than 14 days"
set +e
output=$(env -i PATH="/var/empty" CS_OS_RELEASE="${DEBIAN13}" CS_SSH_PORT=22 CS_UPDATE=0 \
    "${BASH_BIN}" "${ROOT}/ops/bootstrap-vps.sh" --user cstest193c --dry-run 2>&1)
status=$?
set -e
[[ "${status}" -eq 0 ]] || fail "bootstrap dry-run with updates off: ${output}"
assert_contains "plan turns the prune off" "${output}" "Image prune: off (CS_UPDATE=0)"

readme=$(cat "${ROOT}/README.md")
assert_contains "readme documents the weekly prune" "${readme}" "cs-image-prune"
assert_contains "readme names Sunday morning" "${readme}" "Sundays at 05:30 America/Los_Angeles"
assert_contains "readme names the maintenance lock" "${readme}" \
    "and \`cs-image-prune\` share \`/run/lock/cs-server-maintenance.lock\`"

bash -n "${ROOT}/ops/cs-image-prune"
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "${ROOT}/ops/cs-image-prune" "${ROOT}/tests/image_prune_test.sh"
fi

printf 'image prune tests passed\n'
