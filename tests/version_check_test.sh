#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
#
# Version check stays green when a pin is behind upstream. It opens one
# issue, updates that same issue, and closes it only when every lookup
# matches. gh and curl are stubbed; nothing is fetched.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck disable=SC1091
source "${ROOT}/tests/lib.sh"

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

WF="${ROOT}/.github/workflows/version-check.yml"
workflow=$(cat "${WF}")

assert_contains "version check can be run on demand" \
    "${workflow}" "workflow_dispatch:"
assert_contains "version check stays on the Monday schedule" \
    "${workflow}" 'cron: "0 8 * * 1"'
assert_contains "version check passes GITHUB_TOKEN" \
    "${workflow}" "secrets.GITHUB_TOKEN"
assert_contains "version check sets GH_TOKEN from that token" \
    "${workflow}" "GH_TOKEN:"
assert_contains "version check reads releases with gh" \
    "${workflow}" "gh release list"
assert_contains "version check opens an issue" \
    "${workflow}" "gh issue create"
assert_contains "version check reopens that issue" \
    "${workflow}" "gh issue reopen"
assert_contains "version check closes a current issue" \
    "${workflow}" "gh issue close"
assert_contains "version check closes with reason completed" \
    "${workflow}" "--reason completed"
assert_not_contains "version check no longer fails the job for an update" \
    "${workflow}" "please update Containerfile"
assert_not_contains "version check does not run on pull requests" \
    "${workflow}" "pull_request:"
assert_not_contains "version check cannot publish packages" \
    "${workflow}" "packages:"
assert_not_contains "version check cannot write contents" \
    "${workflow}" "contents: write"
assert_not_contains "version check cannot open pull requests" \
    "${workflow}" "pull-requests:"

perms=$(awk '
    $0 == "permissions:" { capture = 1; next }
    capture && $0 !~ /^  / { exit }
    capture { print }
' "${WF}")
assert_eq "version check permissions are contents read and issues write" \
    "$(printf '%s\n' "  contents: read" "  issues: write")" "${perms}"

for arg in REHLDS_VERSION REGAMEDLL_VERSION METAMOD_VERSION REAPI_VERSION AMXMODX_BUILD; do
    assert_contains "version check reads ${arg}" "${workflow}" "${arg}"
done
for repo in rehlds/ReHLDS rehlds/ReGameDLL_CS rehlds/Metamod-R rehlds/ReAPI www.amxmodx.org; do
    assert_contains "version check still queries ${repo}" "${workflow}" "${repo}"
done

extract_block() {
    local begin="$1" end="$2" dest="$3"
    awk -v begin="${begin}" -v end="${end}" '
        index($0, begin) { capture = 1; next }
        index($0, end) { capture = 0 }
        capture {
            sub(/^          /, "")
            print
        }
    ' "${WF}" > "${dest}"
}

SCRIPT="${WORK}/check.sh"
extract_block "# cs-server-version-check-begin" "# cs-server-version-check-end" "${SCRIPT}"
bash -n "${SCRIPT}"

ISSUES="${WORK}/issues.json"
RELEASES="${WORK}/releases"
AMXX_INDEX="${WORK}/amxx.html"
AMXX_OK="${WORK}/amxx-ok"
GH_LOG="${WORK}/gh.log"
ACTIONS="${WORK}/actions"
CURL_LOG="${WORK}/curl.log"
COMMENTS="${WORK}/comments"
CLOSE_REASON="${WORK}/close-reason"
STUBS="${WORK}/stubs"
mkdir -p "${STUBS}" "${RELEASES}" "${AMXX_OK}" "${WORK}/home"
printf '[]\n' > "${ISSUES}"

cat > "${STUBS}/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
url=""
for arg in "$@"; do
    case "${arg}" in
        http://* | https://*) url="${arg}" ;;
    esac
done
printf '%s\n' "${url}" >> "${CURL_LOG}"
if [[ "${url}" == "https://www.amxmodx.org/amxxdrop/1.10/" ]]; then
    cat "${AMXX_INDEX}"
    exit 0
fi
build=$(printf '%s' "${url}" | sed -n 's/.*git\([0-9][0-9]*\)-.*/\1/p')
kind=""
case "${url}" in
    *-base-linux.tar.gz) kind=base ;;
    *-cstrike-linux.tar.gz) kind=cstrike ;;
esac
if [[ -n "${build}" && -n "${kind}" && -f "${AMXX_OK}/${build}.${kind}" ]]; then
    exit 0
fi
exit 1
EOF

cat > "${STUBS}/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "${GH_LOG}"

die() {
    printf 'stub gh: %s\n' "$*" >&2
    exit 1
}

cmd=${1:-}
shift || true
sub=""
if [[ "${cmd}" == "label" || "${cmd}" == "issue" || "${cmd}" == "release" ]]; then
    sub=${1:-}
    shift || true
fi

repo="" number="" title="" label="" body="" body_file="" reason=""
positional=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo | --label | --title | --body | --body-file | --json | --jq | -q | --state | --limit | --color | --description | --reason)
            key=$1
            if [[ $# -lt 2 ]]; then
                die "missing value for ${key}"
            fi
            value=$2
            shift 2
            case "${key}" in
                --repo) repo=${value} ;;
                --label) label=${value} ;;
                --title) title=${value} ;;
                --body) body=${value} ;;
                --body-file) body_file=${value} ;;
                --reason) reason=${value} ;;
            esac
            ;;
        --force) shift ;;
        [0-9]*) number=$1; shift ;;
        -*) die "unhandled flag $1" ;;
        *)
            if [[ -n "${positional}" ]]; then
                die "extra positional $1"
            fi
            positional=$1
            shift
            ;;
    esac
done

if [[ "${cmd}" == "label" && "${sub}" == "create" ]]; then
    [[ -n "${positional}" ]] || die "label create without a name"
    exit 0
fi

if [[ "${cmd}" == "release" && "${sub}" == "list" ]]; then
    file="${RELEASES}/${repo//\//__}.json"
    [[ -f "${file}" ]] || die "no release for ${repo}"
    cat "${file}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "list" ]]; then
    [[ -n "${label}" ]] || die "issue list without a label"
    jq --arg label "${label}" '[.[] | select(any(.labels[]?; . == $label))]' "${ISSUES_JSON}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "view" ]]; then
    [[ -n "${number}" ]] || die "issue view without a number"
    found=$(jq --argjson n "${number}" '[.[] | select(.number == $n)] | length' "${ISSUES_JSON}")
    [[ "${found}" == "1" ]] || die "issue ${number} not found"
    jq --argjson n "${number}" '.[] | select(.number == $n) | {body: (.body // "")}' "${ISSUES_JSON}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "create" ]]; then
    [[ -n "${body_file}" && -f "${body_file}" ]] || die "create without a body file"
    [[ -n "${title}" ]] || die "create without a title"
    [[ -n "${label}" ]] || die "create without a label"
    body=$(cat "${body_file}")
    n=$(jq '([.[].number] | max) // 0' "${ISSUES_JSON}")
    n=$((n + 1))
    tmp=$(mktemp)
    jq --argjson n "${n}" --arg title "${title}" --arg label "${label}" --arg body "${body}" \
        '. + [{number: $n, title: $title, state: "OPEN", body: $body, labels: [$label]}]' \
        "${ISSUES_JSON}" > "${tmp}"
    mv "${tmp}" "${ISSUES_JSON}"
    printf 'create %s\n' "${n}" >> "${ACTIONS}"
    printf 'https://github.com/%s/issues/%s\n' "${repo}" "${n}"
    exit 0
fi

require_issue() {
    [[ -n "${number}" ]] || die "missing issue number"
    found=$(jq --argjson n "${number}" '[.[] | select(.number == $n)] | length' "${ISSUES_JSON}")
    [[ "${found}" == "1" ]] || die "issue ${number} not found"
}

if [[ "${cmd}" == "issue" && "${sub}" == "edit" ]]; then
    require_issue
    [[ -n "${body_file}" && -f "${body_file}" ]] || die "edit without a body file"
    body=$(cat "${body_file}")
    tmp=$(mktemp)
    jq --argjson n "${number}" --arg body "${body}" --arg title "${title}" \
        'map(if .number == $n then .body = $body | .title = (if $title == "" then .title else $title end) else . end)' \
        "${ISSUES_JSON}" > "${tmp}"
    mv "${tmp}" "${ISSUES_JSON}"
    printf 'edit %s\n' "${number}" >> "${ACTIONS}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "comment" ]]; then
    require_issue
    printf '%s\n---\n' "${body}" >> "${COMMENTS}"
    printf 'comment %s\n' "${number}" >> "${ACTIONS}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "reopen" ]]; then
    require_issue
    tmp=$(mktemp)
    jq --argjson n "${number}" 'map(if .number == $n then .state = "OPEN" else . end)' \
        "${ISSUES_JSON}" > "${tmp}"
    mv "${tmp}" "${ISSUES_JSON}"
    printf 'reopen %s\n' "${number}" >> "${ACTIONS}"
    exit 0
fi

if [[ "${cmd}" == "issue" && "${sub}" == "close" ]]; then
    require_issue
    tmp=$(mktemp)
    jq --argjson n "${number}" 'map(if .number == $n then .state = "CLOSED" else . end)' \
        "${ISSUES_JSON}" > "${tmp}"
    mv "${tmp}" "${ISSUES_JSON}"
    printf '%s\n' "${reason}" > "${CLOSE_REASON}"
    printf 'close %s\n' "${number}" >> "${ACTIONS}"
    exit 0
fi

die "unhandled command ${cmd} ${sub}"
EOF
chmod +x "${STUBS}/curl" "${STUBS}/gh"
bash -n "${STUBS}/curl"
bash -n "${STUBS}/gh"

use_pins() {
    cat > "${WORK}/Containerfile" <<EOF
ARG REHLDS_VERSION=$1
ARG REGAMEDLL_VERSION=$2
ARG METAMOD_VERSION=$3
ARG REAPI_VERSION=$4
ARG AMXMODX_BUILD=$5
EOF
}

write_release() {
    local repo="$1" tag="$2" file
    file="${RELEASES}/${repo//\//__}.json"
    if [[ -z "${tag}" ]]; then
        rm -f "${file}"
        return 0
    fi
    jq -n --arg tag "${tag}" '[{tagName: $tag}]' > "${file}"
}

use_releases() {
    write_release rehlds/ReHLDS "$1"
    write_release rehlds/ReGameDLL_CS "$2"
    write_release rehlds/Metamod-R "$3"
    write_release rehlds/ReAPI "$4"
}

use_amxx() {
    : > "${AMXX_INDEX}"
    rm -rf "${AMXX_OK}"
    mkdir -p "${AMXX_OK}"
    local build kind
    while [[ $# -ge 2 ]]; do
        build=$1
        kind=$2
        shift 2
        printf 'amxmodx-1.10.0-git%s-base-linux.tar.gz ' "${build}" >> "${AMXX_INDEX}"
        if [[ "${kind}" == "both" || "${kind}" == "base" ]]; then
            : > "${AMXX_OK}/${build}.base"
        fi
        if [[ "${kind}" == "both" || "${kind}" == "cstrike" ]]; then
            : > "${AMXX_OK}/${build}.cstrike"
        fi
    done
    printf '\n' >> "${AMXX_INDEX}"
}

baseline() {
    printf '[]\n' > "${ISSUES}"
    : > "${COMMENTS}"
    : > "${CLOSE_REASON}"
    use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5490
    use_releases 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358
    use_amxx 5490 both
}

run_check() {
    local rc
    : > "${GH_LOG}"
    : > "${ACTIONS}"
    : > "${CURL_LOG}"
    : > "${COMMENTS}"
    : > "${CLOSE_REASON}"
    : > "${WORK}/out"
    : > "${WORK}/err"
    set +e
    (
        cd "${WORK}"
        env -i \
            PATH="${STUBS}:/usr/bin:/bin" \
            HOME="${WORK}/home" \
            GH_TOKEN="test-token" \
            GITHUB_REPOSITORY="KevinTCoughlin/cs-server" \
            GITHUB_SERVER_URL="https://github.com" \
            GITHUB_RUN_ID="99" \
            ISSUES_JSON="${ISSUES}" \
            RELEASES="${RELEASES}" \
            AMXX_INDEX="${AMXX_INDEX}" \
            AMXX_OK="${AMXX_OK}" \
            GH_LOG="${GH_LOG}" \
            ACTIONS="${ACTIONS}" \
            CURL_LOG="${CURL_LOG}" \
            COMMENTS="${COMMENTS}" \
            CLOSE_REASON="${CLOSE_REASON}" \
            bash "${SCRIPT}"
    ) > "${WORK}/out" 2> "${WORK}/err"
    rc=$?
    set -e
    printf '%s\n' "${rc}" > "${WORK}/code"
}

expect_code() {
    local desc="$1" want="$2"
    if [[ "$(cat "${WORK}/code")" != "${want}" ]]; then
        printf 'FAIL: %s\n  exit: %s\n  stdout:\n%s\n  stderr:\n%s\n  actions:\n%s\n  gh:\n%s\n' \
            "${desc}" "$(cat "${WORK}/code")" "$(cat "${WORK}/out")" "$(cat "${WORK}/err")" \
            "$(cat "${ACTIONS}")" "$(cat "${GH_LOG}")" >&2
        exit 1
    fi
}

issue_count() {
    jq 'length' "${ISSUES}"
}

issue_state() {
    jq -r --argjson n "$1" '.[] | select(.number == $n) | .state' "${ISSUES}"
}

issue_body() {
    jq -r --argjson n "$1" '.[] | select(.number == $n) | .body' "${ISSUES}"
}

seed_issue() {
    local number="$1" state="$2" body="$3"
    local tmp
    tmp=$(mktemp)
    jq --argjson n "${number}" --arg state "${state}" --arg body "${body}" \
        --arg title "Upstream component updates" --arg label "upstream-update" \
        '. + [{number: $n, title: $title, state: $state, body: $body, labels: [$label]}]' \
        "${ISSUES}" > "${tmp}"
    mv "${tmp}" "${ISSUES}"
}

baseline
run_check
expect_code "current pins succeed" 0
assert_eq "current pins do not touch an issue" "" "$(cat "${ACTIONS}")"
assert_contains "current pins say so" "$(cat "${WORK}/out")" "All components are up to date."
assert_contains "current pins name AMX Mod X" "$(cat "${WORK}/out")" "AMX Mod X: build 5490 (up to date)"
assert_contains "lists every labeled issue, open or closed" "$(cat "${GH_LOG}")" "--state all"
assert_not_contains "current pins do not open an issue" "$(cat "${WORK}/out")" "Opened "

use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5488
use_amxx 5492 base 5490 both 5488 both
run_check
expect_code "an AMX update succeeds" 0
assert_eq "the first update opens one issue" "create 1" "$(cat "${ACTIONS}")"
assert_eq "one issue exists" "1" "$(issue_count)"
body=$(issue_body 1)
assert_contains "the issue names the pin" "${body}" "5488"
assert_contains "the issue names the newest complete build" "${body}" "5490"
assert_not_contains "an incomplete newer build is not the update" "${body}" "5492"
assert_contains "the issue is marked so a later run can find it" "${body}" "<!-- cs-server-version-check -->"
assert_contains "the issue links the build" "${body}" "amxmodx-1.10.0-git5490-base-linux.tar.gz"
assert_contains "the issue points at the workflow run" "${body}" "actions/runs/99"
assert_contains "the log names the update" "$(cat "${WORK}/out")" "update available"

run_check
expect_code "the same update succeeds again" 0
assert_eq "the same update does not open or edit again" "" "$(cat "${ACTIONS}")"
assert_eq "still one issue" "1" "$(issue_count)"
assert_contains "the same list is left in place" "$(cat "${WORK}/out")" "already has this list."

use_amxx 5491 both 5490 both
run_check
expect_code "a newer build still succeeds" 0
assert_eq "a changed list edits and comments" "$(printf '%s\n' "edit 1" "comment 1")" "$(cat "${ACTIONS}")"
assert_eq "still the same issue" "1" "$(issue_count)"
assert_contains "the issue now names 5491" "$(issue_body 1)" "5491"
assert_contains "the comment names the new build" "$(cat "${COMMENTS}")" "5488 -> 5491"

jq '.[0].state = "CLOSED"' "${ISSUES}" > "${WORK}/closed.json"
mv "${WORK}/closed.json" "${ISSUES}"
run_check
expect_code "a closed issue with the same update succeeds" 0
assert_eq "the closed issue is reopened, not replaced" "$(printf '%s\n' "reopen 1" "comment 1")" "$(cat "${ACTIONS}")"
assert_eq "reopen leaves one issue" "1" "$(issue_count)"
assert_eq "the issue is open again" "OPEN" "$(issue_state 1)"
assert_contains "reopen says updates are back" "$(cat "${COMMENTS}")" "available again"

use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5491
use_releases 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358
use_amxx 5491 both
run_check
expect_code "matching pins succeed" 0
assert_eq "a recovered check comments and closes" "$(printf '%s\n' "comment 1" "close 1")" "$(cat "${ACTIONS}")"
assert_eq "the issue is closed" "CLOSED" "$(issue_state 1)"
assert_eq "the close reason is completed" "completed" "$(cat "${CLOSE_REASON}")"
assert_contains "the close comment says the pins match" "$(cat "${COMMENTS}")" "match upstream"

run_check
expect_code "a second current run succeeds" 0
assert_eq "an already closed issue is left closed" "" "$(cat "${ACTIONS}")"

printf '[]\n' > "${ISSUES}"
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5488
use_releases 3.16.0.900 5.30.0.814 1.3.0.149 ""
use_amxx 5490 both
run_check
expect_code "a release update with one failed lookup succeeds" 0
assert_eq "that run opens one issue" "create 1" "$(cat "${ACTIONS}")"
body=$(issue_body 1)
assert_contains "the issue names the ReHLDS update" "${body}" "3.16.0.900"
assert_contains "the issue links the release" "${body}" "https://github.com/rehlds/ReHLDS/releases/tag/3.16.0.900"
assert_contains "the issue names the AMX update" "${body}" "5490"
assert_contains "the issue keeps the component that could not be checked" "${body}" "ReAPI"
assert_not_contains "a failed lookup is not described as current" "$(cat "${WORK}/out")" "All components are up to date."

use_releases 3.16.0.900 5.30.0.814 1.3.0.149 5.29.0.358
use_pins 3.16.0.900 5.30.0.814 1.3.0.149 5.29.0.358 5490
run_check
expect_code "recovery after a failed lookup succeeds" 0
assert_eq "the issue closes once every lookup matches" "$(printf '%s\n' "comment 1" "close 1")" "$(cat "${ACTIONS}")"

printf '[]\n' > "${ISSUES}"
use_releases 3.15.0.896 5.30.0.814 1.3.0.149 ""
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5490
use_amxx 5490 both
run_check
expect_code "a failed lookup with no issue succeeds" 0
assert_eq "a failed lookup does not open an issue" "" "$(cat "${ACTIONS}")"
assert_contains "a failed lookup is reported" "$(cat "${WORK}/out")" "could not be checked"
assert_contains "the missing release is named" "$(cat "${WORK}/out")" "ReAPI"

# An open issue stays open when a later run cannot check one component.
use_releases "" 5.30.0.814 1.3.0.149 5.29.0.358
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5488
use_amxx 5490 both
run_check
expect_code "seed an open issue" 0
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5490
use_amxx 5490 both
run_check
expect_code "an open issue stays open when a lookup fails" 0
assert_not_contains "a failed lookup does not close the issue" "$(cat "${ACTIONS}")" "close "
assert_eq "the issue remains open" "OPEN" "$(issue_state 1)"
assert_contains "the body names the lookup that failed" "$(issue_body 1)" "ReHLDS"

printf '[]\n' > "${ISSUES}"
seed_issue 2 CLOSED "<!-- cs-server-version-check -->"
seed_issue 5 OPEN "old list"
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5488
use_releases 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358
use_amxx 5490 both
run_check
expect_code "two existing issues still succeed" 0
assert_contains "the open issue is the one updated" "$(cat "${ACTIONS}")" "edit 5"
assert_not_contains "the closed issue is not reopened beside an open one" "$(cat "${ACTIONS}")" "reopen "
assert_not_contains "a third issue is not opened" "$(cat "${ACTIONS}")" "create "
assert_eq "the open issue stays open" "OPEN" "$(issue_state 5)"
assert_eq "the closed issue stays closed" "CLOSED" "$(issue_state 2)"

printf '[]\n' > "${ISSUES}"
seed_issue 8 CLOSED "<!-- cs-server-version-check -->"
seed_issue 2 CLOSED "<!-- cs-server-version-check -->"
run_check
expect_code "two closed issues still succeed" 0
assert_contains "the oldest closed issue is reopened" "$(cat "${ACTIONS}")" "reopen 2"
assert_not_contains "the newer closed issue is not a second issue" "$(cat "${ACTIONS}")" "reopen 8"
assert_not_contains "no new issue is opened" "$(cat "${ACTIONS}")" "create "
assert_eq "the older issue is open" "OPEN" "$(issue_state 2)"
assert_eq "the newer issue stays closed" "CLOSED" "$(issue_state 8)"

use_releases "v1.2.3 (beta)" 5.30.0.814 1.3.0.149 5.29.0.358
use_pins 3.15.0.896 5.30.0.814 1.3.0.149 5.29.0.358 5490
use_amxx 5490 both
printf '[]\n' > "${ISSUES}"
run_check
expect_code "an unusual release tag still succeeds" 0
body=$(issue_body 1)
assert_contains "the unusual tag is still listed" "${body}" "v1.2.3 (beta)"
assert_not_contains "an unusual tag is not turned into a link" "${body}" "releases/tag/"

rm -f "${WORK}/Containerfile"
run_check
expect_code "a missing Containerfile fails" 1
assert_contains "the missing file is named" "$(cat "${WORK}/err")" "Containerfile not found"
assert_eq "a missing Containerfile opens nothing" "" "$(cat "${ACTIONS}")"

printf 'ARG REHLDS_VERSION=1\n' > "${WORK}/Containerfile"
run_check
expect_code "a missing pin fails" 1
assert_contains "the missing pin is named" "$(cat "${WORK}/err")" "missing ARG REGAMEDLL_VERSION"
assert_eq "a missing pin opens nothing" "" "$(cat "${ACTIONS}")"

echo "version check tests passed"
