#!/usr/bin/env bash
set -e
set -o pipefail

if [[ -z $1 ]]; then
    echo "Usage: $0 <path-to-argo-app-file>"
    exit 1
fi

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ARGO_APP_FILE="$1"
ARGO_APP_NAME=$(cat $ARGO_APP_FILE | yq '.metadata.name')
ARGOCD_APP_DIFF_CMD="argocd app diff --hard-refresh --diff-exit-code 10 $ARGOCD_EXTRA_OPTS $ARGO_APP_NAME"

IS_MULTI_SOURCES_APP=$(cat $ARGO_APP_FILE | yq '.spec | has("sources")')
if [[ "$IS_MULTI_SOURCES_APP" = "true" ]]; then
    SOURCE_POSITION=1
    for SOURCE in $(cat $ARGO_APP_FILE | yq '.spec.sources[] | "\(.repoURL)|\(.targetRevision)|\(.chart)"'); do
        REPO_URL=$(echo $SOURCE | cut -d '|' -f 1)
        REVISION=$(echo $SOURCE | cut -d '|' -f 2)
        CHART=$(echo $SOURCE | cut -d '|' -f 3)
        REVISION=$(git_repo_revision $REPO_URL $REVISION $CHART)
        ARGOCD_APP_DIFF_CMD+=" --source-positions $SOURCE_POSITION --revisions $REVISION"
        SOURCE_POSITION=$((SOURCE_POSITION + 1))
    done
else
    SOURCE=$(cat $ARGO_APP_FILE | yq '.spec.source | "\(.repoURL)|\(.targetRevision)|\(.chart)"')
    REPO_URL=$(echo $SOURCE | cut -d '|' -f 1)
    REVISION=$(echo $SOURCE | cut -d '|' -f 2)
    CHART=$(echo $SOURCE | cut -d '|' -f 3)
    REVISION=$(git_repo_revision $REPO_URL $REVISION $CHART)
    ARGOCD_APP_DIFF_CMD+=" --revision $REVISION"
fi

eval $ARGOCD_APP_DIFF_CMD
