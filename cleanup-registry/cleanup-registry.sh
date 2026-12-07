#!/usr/bin/env bash
#
# Delete the versions of a ghcr.io container package that no kept image needs.
#
# Each image is one tagged version, its index, and the untagged manifests and
# attestations the index references. This keeps:
#   - every image with a tag other than a release candidate (X.Y.Z-rcN) or a
#     git sha, such as a release X.Y.Z,
#   - the newest KEEP images whose tags are all release candidates or git shas,
#   - every version a kept image's index references,
#   - every untagged version younger than an hour, since a build may still be
#     pushing the image it belongs to,
# and deletes the rest: the older images, then the versions only they referenced.
#
# Usage: cleanup-registry.sh [--dry-run] <owner> <package> [keep]
#
# GH_TOKEN must read and delete the package's versions, and docker must be
# logged in to ghcr.io to read the indexes. --dry-run only prints what it would
# delete.

set -euo pipefail
shopt -s inherit_errexit

DRY_RUN=false
if [[ ${1:-} == --dry-run ]]; then
    DRY_RUN=true
    shift
fi

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 [--dry-run] <owner> <package> [keep]"
    exit 1
fi

OWNER="$1"
PACKAGE="$2"
KEEP="${3:-10}"
VERSIONS_URL="https://api.github.com/users/$OWNER/packages/container/$PACKAGE/versions"
DISPOSABLE_TAG='^([0-9]+\.[0-9]+\.[0-9]+-rc[0-9]+|[0-9a-f]{40})$'

function api() {
    curl -fsSL --retry 3 \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$@"
}

# Prints every version of the package as {id, digest, created, tags}, one per line.
function list_versions() {
    local page batch
    for ((page = 1; ; page++)); do
        batch=$(api "$VERSIONS_URL?per_page=100&page=$page")
        if [[ $(jq length <<< "$batch") -eq 0 ]]; then
            break
        fi
        jq -c '.[] | {id, digest: .name, created: .created_at, tags: .metadata.container.tags}' <<< "$batch"
    done
}

# Prints the digests an index references: a manifest and an attestation per platform.
# A single image manifest references none.
function list_children() {
    docker buildx imagetools inspect --raw "ghcr.io/$OWNER/$PACKAGE@$1" | jq -r '.manifests[]?.digest'
}

VERSIONS=$(list_versions | jq -s 'sort_by(.created) | reverse')

PLAN=$(jq --arg re "$DISPOSABLE_TAG" --argjson keep "$KEEP" '
    map(select(.tags | length > 0)) as $tagged
    | ($tagged | map(select(all(.tags[]; test($re))))) as $disposable
    | {
        kept: (($tagged - $disposable) + $disposable[:$keep]),
        deleted: $disposable[$keep:],
        untagged: map(select(.tags | length == 0))
    }' <<< "$VERSIONS")

REFERENCED=$(jq -r '.kept[].digest' <<< "$PLAN" | while read -r DIGEST; do list_children "$DIGEST"; done | jq -R . | jq -s unique)

# The older images first, so a run that stops halfway leaves no index without its children.
DELETE=$(jq --argjson referenced "$REFERENCED" '
    (now - 3600 | todate) as $cutoff
    | .deleted + (.untagged | map(select((.digest | IN($referenced[]) | not) and .created < $cutoff)))
    ' <<< "$PLAN")

echo "Keeping $(jq '.kept | length' <<< "$PLAN") tagged images of $OWNER/$PACKAGE:"
jq -r '.kept[] | "  \(.created)  \(.tags | join(","))"' <<< "$PLAN"
echo "Keeping $(jq length <<< "$REFERENCED") versions they reference."
echo "Deleting $(jq length <<< "$DELETE") of $(jq length <<< "$VERSIONS") versions:"
jq -r '.[] | "  \(.created)  \(.id)  \(.digest)  \(.tags | join(",") | if . == "" then "untagged" else . end)"' <<< "$DELETE"

if [[ $DRY_RUN == true ]]; then
    echo "Dry run: nothing deleted."
    exit 0
fi

jq -r '.[].id' <<< "$DELETE" | while read -r ID; do
    api -X DELETE "$VERSIONS_URL/$ID"
done
