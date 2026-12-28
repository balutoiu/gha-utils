#!/usr/bin/env bash

if [[ -z $1 ]]; then
    echo "Usage: $0 <PR_NUMBER>"
    exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

function argocd_app_diff_markdown() {
    local DIFF_FILE="$1"
    local SUMMARY="$2"
    local FENCE_LANG="$3"
    echo ""
    echo "<details>"
    echo "<summary>${SUMMARY}</summary>"
    echo ""
    echo "\`\`\`${FENCE_LANG}"
    cat $DIFF_FILE 2>&1
    echo ""
    echo '```'
    echo ""
    echo "</details>"
}

# Print "<CLUSTER_NAME>/<APP_NAME>" for each app with a source path in one of the given chart dirs.
function get_apps_of_charts() {
    local CHART_DIRS="$1"
    local APP_FILE
    for APP_FILE in argo-cd/apps/*/*.yaml; do
        yq '(.spec.source.path, .spec.sources[].path) | select(. != null)' $APP_FILE | sed 's#/*$##' | grep -qxF "$CHART_DIRS" || continue
        APP_FILE="${APP_FILE#argo-cd/apps/}"
        echo "${APP_FILE%.yaml}"
    done
}

# Print what each source of the app on stdin is, without its revision and values.
function app_sources() {
    yq '(.spec.sources // [.spec.source])[] | [.repoURL, .chart // "", .path // "", .ref // ""] | join("|")'
}

function get_modified_argo_app_files() {
    local PR_NUMBER="$1"
    local CHANGED_FILES CHART_DIRS
    CHANGED_FILES=$(gh pr diff --name-only $PR_NUMBER)
    CHART_DIRS=$(grep -E "^charts/[^/]+/" <<< "$CHANGED_FILES" | cut -d '/' -f1,2 | sort -u)
    {
        # This extracts lines in the format "<CLUSTER_NAME>/<APP_NAME>" from the files modified in the pull request.
        grep -E "^argo-cd/apps/|^argo-cd/helm_values/|^argo-cd/extras/" <<< "$CHANGED_FILES" | cut -d '/' -f3- | cut -d '/' -f1,2 | cut -d '.' -f1
        # A changed chart under charts/ changes every app that renders it.
        [[ -n "$CHART_DIRS" ]] && get_apps_of_charts "$CHART_DIRS"
    } | sort | uniq | while read line; do
        CLUSTER_NAME="${line%%/*}"
        if [[ -n "$ARGOCD_APP_DIFF_CLUSTERS" && " $ARGOCD_APP_DIFF_CLUSTERS " != *" $CLUSTER_NAME "* ]]; then
            continue
        fi
        APP_FILE="argo-cd/apps/${line}.yaml" && [[ -f $APP_FILE ]] && echo $APP_FILE
    done
}

export KUBECTL_EXTERNAL_DIFF="diff -u"

PR_NUMBER="$1"
DIFF_COMMENT_FILE="/tmp/gh-diff-comment.md"
DIFF_DIR="/tmp/argo-diffs"

FAILED_APP_FILES=()

trap 'rm -rf $DIFF_DIR $DIFF_COMMENT_FILE' EXIT

APP_FILES=$(get_modified_argo_app_files $PR_NUMBER)
if [[ -z "$APP_FILES" ]]; then
    echo "No changes to Argo CD application files were found in this pull request."
    exit 0
fi

echo "⏳ Generating Argo CD app diffs for:"
echo $APP_FILES | tr ' ' '\n' | sed 's/^/ - /'
echo ""

for APP_FILE in $APP_FILES; do
    echo "🚀 Processing Argo CD app file: $APP_FILE"
    rm -rf $DIFF_DIR
    mkdir -p $DIFF_DIR
    CLUSTER_NAME="$(echo $APP_FILE | cut -d '/' -f 3)"
    export ARGOCD_EXTRA_OPTS="--argocd-context $CLUSTER_NAME"
    APP_NAME="$(yq '.metadata.name' $APP_FILE)"
    #
    # Get Argo CD app diff output, or for an app Argo CD doesn't have yet, the manifests it would create.
    # argocd app diff renders the sources that the live app has, so it can't show an added, removed or moved one.
    #
    # Exit code 10 means a diff was found, anything else non-zero is an error.
    # Not 1 or 20, which the argocd CLI uses for its own errors.
    #
    NOTE=""
    if ! KNOWN_APPS=$(argocd app list $ARGOCD_EXTRA_OPTS -o name 2>&1); then
        echo "$KNOWN_APPS" > $DIFF_DIR/argo-app.diff
        RC=1
    elif grep -qxE "([^/]+/)?${APP_NAME}" <<< "$KNOWN_APPS"; then
        if ! LIVE_APP=$(argocd app get $ARGOCD_EXTRA_OPTS $APP_NAME -o json 2>&1); then
            echo "$LIVE_APP" > $DIFF_DIR/argo-app.diff
            RC=1
        elif [[ "$(app_sources <<< "$LIVE_APP")" != "$(app_sources < $APP_FILE)" ]]; then
            ${DIR}/render-new-app.sh $APP_FILE > $DIFF_DIR/argo-app.diff 2>&1 && RC=0 || RC=$?
            if [[ $RC -eq 10 ]]; then
                NOTE=":twisted_rightwards_arrows: This pull request changes the sources of \`${APP_NAME}\` on \`${CLUSTER_NAME}\`, which Argo CD can't diff. These are all manifests of the app as helm template rendered them from this pull request, also those that are live already."
            fi
        else
            ${DIR}/show-app-diff.sh $APP_FILE > $DIFF_DIR/argo-app.diff 2>&1 && RC=0 || RC=$?
        fi
    else
        ${DIR}/render-new-app.sh $APP_FILE > $DIFF_DIR/argo-app.diff 2>&1 && RC=0 || RC=$?
        if [[ $RC -eq 10 ]]; then
            NOTE=":new: \`${APP_NAME}\` is new on \`${CLUSTER_NAME}\`: helm template rendered these manifests from this pull request, and Argo CD would create them all."
        fi
    fi
    if [[ $RC -eq 0 ]]; then
        # Say so, or an empty diff reads the same as a run that printed nothing.
        TITLE="Argo CD App Diff"
        NOTE=":white_check_mark: No changes: the rendered manifests match the live state on \`${CLUSTER_NAME}\`."
        SUMMARY=":open_file_folder: Show Output"
        FENCE_LANG="text"
    elif [[ $RC -ne 10 ]]; then
        echo "::error file=${APP_FILE}::Argo CD app diff failed (exit code ${RC})"
        cat $DIFF_DIR/argo-app.diff
        FAILED_APP_FILES+=("$APP_FILE")
        TITLE="Argo CD App Diff Failed"
        SUMMARY=":x: Show Error"
        FENCE_LANG="text"
    else
        TITLE="Argo CD App Diff"
        SUMMARY=":open_file_folder: Show Output"
        FENCE_LANG="diff"
    fi
    #
    # Handle large diffs by splitting into parts.
    #
    if [[ $(wc -c < $DIFF_DIR/argo-app.diff) -gt 65000 ]]; then
        split -b 65000 --additional-suffix=.diff $DIFF_DIR/argo-app.diff $DIFF_DIR/argo-app-diff-part-
        rm $DIFF_DIR/argo-app.diff
    fi
    #
    # Build the markdown comment(s) for the Argo CD app diff output, and post to the PR.
    #
    TOTAL_PARTS=$(ls $DIFF_DIR/*.diff | wc -l | tr -d ' ')
    PART_COUNT=1
    for PART_FILE in $DIFF_DIR/*.diff; do
        echo "## ${TITLE}" > $DIFF_COMMENT_FILE
        echo "### (${PART_COUNT}/${TOTAL_PARTS}) \`${APP_FILE}\`" >> $DIFF_COMMENT_FILE
        if [[ -n "$NOTE" ]]; then
            echo "" >> $DIFF_COMMENT_FILE
            echo "$NOTE" >> $DIFF_COMMENT_FILE
        fi
        # Skip the output block when there is no output, such as a diff with no changes.
        if grep -q '[^[:space:]]' $PART_FILE; then
            argocd_app_diff_markdown $PART_FILE "$SUMMARY" $FENCE_LANG >> $DIFF_COMMENT_FILE
        fi
        gh pr comment $PR_NUMBER -F $DIFF_COMMENT_FILE
        PART_COUNT=$(($PART_COUNT + 1))
    done
done

if [[ ${#FAILED_APP_FILES[@]} -gt 0 ]]; then
    echo ""
    echo "❌ Argo CD app diff failed for:"
    printf ' - %s\n' "${FAILED_APP_FILES[@]}"
    exit 1
fi
