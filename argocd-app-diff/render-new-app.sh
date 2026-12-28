#!/usr/bin/env bash
# Renders an app Argo CD doesn't have yet, or whose sources change, with helm template, as added files with Secrets masked.
# It renders only the source fields the gitops repos use, and fails on any other.
# The cluster's API versions from Argo CD keep a chart's .Capabilities checks true to the cluster.
# Usage: render-new-app.sh <path-to-argo-app-file>
# Env:   ARGOCD_EXTRA_OPTS  argocd flags that pick the Argo CD, such as --argocd-context horizon
#        GH_TOKEN           reads the repo under review
# Exit: 10 rendered, anything else an error.
set -eo pipefail

if [[ -z $1 ]]; then
    echo "Usage: $0 <path-to-argo-app-file>"
    exit 1
fi

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APP_FILE="$1"
UNSUPPORTED=$(yq '[(.spec.sources // [.spec.source])[] | (
    (keys - ["repoURL", "targetRevision", "chart", "path", "ref", "helm", "directory"]),
    ((.helm // {}) | keys - ["valueFiles", "releaseName", "skipCrds", "skipSchemaValidation"] | map("helm." + .)),
    ((.directory // {}) | keys - ["recurse"] | map("directory." + .)),
    ((.helm.valueFiles // []) | map(select(test("^\\$") | not) | "value file " + .)))
] | flatten | unique | join(", ")' "$APP_FILE")
if [[ -n $UNSUPPORTED ]]; then
    echo "render-new-app: this doesn't render $UNSUPPORTED" >&2
    exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

function source_field() {
    yq "(.spec.sources // [.spec.source]) | .[$1].$2 // \"\"" "$APP_FILE"
}

# git_tree <url> <revision> <dir>
function git_tree() {
    mkdir -p "$3"
    git -C "$3" init -q
    git -C "$3" -c credential.helper='!gh auth git-credential' fetch -q --depth 1 "$1" "$2"
    git -C "$3" checkout -q FETCH_HEAD
}

APP_NAME=$(yq '.metadata.name' "$APP_FILE")
CLUSTER=$(argocd cluster get $ARGOCD_EXTRA_OPTS "$(yq '.spec.destination.server' "$APP_FILE")" -o json)
HELM_ARGS=(
    --namespace "$(yq '.spec.destination.namespace // ""' "$APP_FILE")"
    --kube-version "$(yq -p json '.info.serverVersion' <<< "$CLUSTER")"
    --api-versions "$(yq -p json '.info.apiVersions // [] | join(",")' <<< "$CLUSTER")"
)
COUNT=$(yq '(.spec.sources // [.spec.source]) | length' "$APP_FILE")

# Check out the sources that value files name as $<ref>/<path>.
for ((i = 0; i < COUNT; i++)); do
    REF=$(source_field $i ref)
    REPO_URL=$(source_field $i repoURL)
    [[ -z $REF ]] || git_tree "$REPO_URL" "$(git_repo_revision "$REPO_URL" "$(source_field $i targetRevision)")" "$WORK/ref/$REF"
done

SOURCES=()
for ((i = 0; i < COUNT; i++)); do
    REPO_URL=$(source_field $i repoURL)
    CHART=$(source_field $i chart)
    SOURCE_PATH=$(source_field $i path)
    REVISION=$(git_repo_revision "$REPO_URL" "$(source_field $i targetRevision)" "$CHART")
    [[ -n $CHART$SOURCE_PATH ]] || continue
    SOURCES+=("# source $((i + 1)): ${CHART:-$SOURCE_PATH} from $REPO_URL at $REVISION")

    ARGS=("${HELM_ARGS[@]}")
    while read -r VALUES; do
        [[ -z $VALUES ]] || ARGS+=(--values "${VALUES/#\$/$WORK/ref/}")
    done < <(source_field $i 'helm.valueFiles[]')
    [[ $(source_field $i helm.skipCrds) == true ]] || ARGS+=(--include-crds)
    [[ $(source_field $i helm.skipSchemaValidation) != true ]] || ARGS+=(--skip-schema-validation)
    RELEASE=$(source_field $i helm.releaseName)
    RELEASE=${RELEASE:-$APP_NAME}

    if [[ -n $CHART && $REPO_URL == https://* ]]; then
        helm template "$RELEASE" "$CHART" --repo "$REPO_URL" --version "$REVISION" "${ARGS[@]}"
    elif [[ -n $CHART ]]; then
        # Argo CD names an OCI chart's registry with no scheme.
        helm template "$RELEASE" "oci://$REPO_URL/$CHART" --version "$REVISION" "${ARGS[@]}"
    else
        git_tree "$REPO_URL" "$REVISION" "$WORK/src/$i"
        DIR="$WORK/src/$i/$SOURCE_PATH"
        if [[ -f $DIR/Chart.yaml ]]; then
            helm template "$RELEASE" "$DIR" "${ARGS[@]}"
        else
            DEPTH=(-maxdepth 1)
            [[ $(source_field $i directory.recurse) != true ]] || DEPTH=()
            find "$DIR" "${DEPTH[@]}" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 | sort -z | xargs -0 -r yq ea '.'
        fi
    fi
    echo "---"
done >"$WORK/manifests.yaml"

echo "# helm template rendered $APP_NAME from the pull request."
printf '%s\n' "${SOURCES[@]}"
yq -N 'select(.) | ((select(.kind | test("List$")) | .items[]) // .) |
    (select(.kind == "Secret" and has("data")) | .data[]) = "++++++++" |
    (select(.kind == "Secret" and has("stringData")) | .stringData[]) = "++++++++" |
    "\n===== " + .apiVersion + " " + .kind + " " + (.metadata.namespace // "") + "/" + .metadata.name + " ======\n" + (to_yaml | sub("(?m)^"; "+"))' \
    "$WORK/manifests.yaml"
exit 10
