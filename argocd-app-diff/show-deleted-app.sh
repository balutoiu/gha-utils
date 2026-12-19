#!/usr/bin/env bash
# Lists, as Markdown, the live objects that go when Argo CD deletes an app. Those that hold data come first.
# Usage: show-deleted-app.sh <app-name>
# Env:   ARGOCD_EXTRA_OPTS  argocd flags that pick the Argo CD, such as --argocd-context horizon
set -eo pipefail

if [[ -z $1 ]]; then
    echo "Usage: $0 <app-name>"
    exit 1
fi

# Kinds whose deletion destroys data: CNPG deletes a Cluster's volumes with it, and a CRD or Namespace takes everything in it.
DATA_KINDS='^(Cluster\.postgresql\.cnpg\.io|PersistentVolumeClaim|PersistentVolume|Namespace|CustomResourceDefinition\..*|Application\.argoproj\.io) '

KNOWN_APPS=$(argocd app list $ARGOCD_EXTRA_OPTS -o name)
if ! grep -qxE "([^/]+/)?$1" <<< "$KNOWN_APPS"; then
    echo "Argo CD doesn't have \`$1\`, so nothing is deleted."
    exit 0
fi

APP=$(argocd app get $ARGOCD_EXTRA_OPTS "$1" -o json)
OBJECTS=$(yq -p json -r '.status.resources // [] | .[] |
    ([.kind, .group] | map(select(. != null and . != "")) | join(".")) + " " +
    ([.namespace, .name] | map(select(. != null and . != "")) | join("/"))' <<< "$APP" | sort)
FINALIZER=$(yq -p json -r '.metadata.finalizers // [] | .[] | select(test("^resources-finalizer\.argocd\.argoproj\.io"))' <<< "$APP")

if [[ -z $OBJECTS ]]; then
    echo "\`$1\` manages no objects, so only the app itself is deleted."
    exit 0
fi
COUNT=$(wc -l <<< "$OBJECTS")
if [[ -z $FINALIZER ]]; then
    echo "\`$1\` has no \`resources-finalizer\`, so Argo CD deletes the app and **leaves its $COUNT objects running**."
else
    DATA=$(grep -E "$DATA_KINDS" <<< "$OBJECTS" || true)
    if [[ -n $DATA ]]; then
        echo ":warning: **Merging deletes objects that hold data:**"
        echo ""
        sed 's/.*/- `&`/' <<< "$DATA"
        echo ""
    fi
    echo "Merging deletes the app and its $COUNT live objects, and whatever those own."
fi
echo ""
echo "<details>"
echo "<summary>:open_file_folder: Show Objects</summary>"
echo ""
echo '```text'
echo "$OBJECTS"
echo '```'
echo ""
echo "</details>"
