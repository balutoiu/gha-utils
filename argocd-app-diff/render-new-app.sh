#!/usr/bin/env bash
# Renders an app that Argo CD doesn't have yet, from its app file in the pull request, with Argo CD's own
# repo-server: the argocd binary, run on localhost as argocd-repo-server. Each source goes to it as the application
# controller sends it, with the settings, cluster versions, project and repos of the live Argo CD, which this
# script only reads. It prints each manifest as an added file, in argocd app diff's format, with a Secret's values
# masked.
# Usage: render-new-app.sh <path-to-argo-app-file>
# Env:   ARGOCD_EXTRA_OPTS  argocd flags that pick the Argo CD, such as --argocd-context horizon
#        ARGOCD_URL         that Argo CD's http(s)://<host>[:<port>], for its settings
#        GH_TOKEN           reads the repo under review
#        ARGOCD_PROTO_DIR   the repo-server's protos and those they import, as action.yml fetches them
# Needs on PATH: argocd, argocd-repo-server (a link to argocd), Argo CD's git-verify-wrapper.sh, grpcurl, helm,
# kustomize, git, yq, curl.
# Exit: 10 rendered, anything else an error.
set -eo pipefail

if [[ -z $1 || -z $ARGOCD_URL || -z $ARGOCD_PROTO_DIR ]]; then
    echo "Usage: ARGOCD_URL=<url> ARGOCD_PROTO_DIR=<dir> $0 <path-to-argo-app-file>"
    exit 1
fi

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APP_FILE="$1"
SOURCES='(.spec.sources // [.spec.source])'
REPO_SERVER="127.0.0.1:${ARGOCD_REPO_SERVER_PORT:-18081}"
MASK='++++++++'

WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/render-new-app.XXXXXX")
export WORK
REPO_SERVER_PID=""
function cleanup() {
    if [[ -n $REPO_SERVER_PID ]]; then
        kill $REPO_SERVER_PID 2>/dev/null || true
        wait $REPO_SERVER_PID 2>/dev/null || true
    fi
    # The repo-server takes the read bit off its clones.
    chmod -R u+rwX "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

function fail() {
    echo "render-new-app: $*" >&2
    exit 1
}

function start_repo_server() {
    mkdir -p "$WORK/tmp" "$WORK/tls" "$WORK/ssh" "$WORK/gnupg"
    # Without Redis, a failed render would cache its failure and answer with Redis's error instead of its own.
    TMPDIR="$WORK/tmp" \
        ARGOCD_GPG_ENABLED=false \
        ARGOCD_GNUPGHOME="$WORK/gnupg" \
        ARGOCD_PAUSE_GEN_AFTER_FAILED_ATTEMPTS=0 \
        ARGOCD_TLS_DATA_PATH="$WORK/tls" \
        ARGOCD_SSH_DATA_PATH="$WORK/ssh" \
        ARGOCD_ASK_PASS_SOCK="$WORK/ask-pass.sock" \
        argocd-repo-server --address 127.0.0.1 --port "${REPO_SERVER##*:}" \
        --metrics-address 127.0.0.1 --metrics-port "$((${REPO_SERVER##*:} + 3))" --disable-tls --client-ca-path "" \
        --redis 127.0.0.1:1 --revision-cache-lock-timeout 0 --loglevel warn >"$WORK/repo-server.log" 2>&1 &
    REPO_SERVER_PID=$!
    # The repo-server runs without the Redis it caches in, which only makes each cache call a logged miss.
    for _ in $(seq 60); do
        grpcurl -plaintext "$REPO_SERVER" list >/dev/null 2>&1 && return 0
        kill -0 $REPO_SERVER_PID 2>/dev/null || break
        sleep 0.5
    done
    tail -n 20 "$WORK/repo-server.log" >&2
    fail "argocd-repo-server didn't start"
}

# The repo-server reports its own errors in the gRPC answer; its log helps when it says nothing more.
function repo_server_log() {
    grep -v -i 'redis\|cache' "$WORK/repo-server.log" | tail -n 20 >&2 || true
}

# Print, as one line of JSON, the repository Argo CD has for a URL, as the application controller looks it up, or
# just the URL when Argo CD has none. The repo under review gets the GitHub token as its credentials.
function repo_json() {
    local URL=$1
    local KEY
    KEY=$(echo "$URL" | tr '[:upper:]' '[:lower:]' | sed -E 's#/$##; s#\.git$##')
    local CREDS='.'
    if is_self_repo "$URL" && [[ -n $GH_TOKEN ]]; then
        CREDS='.username = "x-access-token" | .password = strenv(GH_TOKEN)'
    fi
    URL="$URL" KEY="$KEY" yq -o json -I 0 \
        '([.[] | select((.repo | downcase | sub("/$"; "") | sub("[.]git$"; "")) == strenv(KEY))] | .[0]) // {"repo": strenv(URL)}
        | del(.connectionState) | '"$CREDS" "$WORK/repos.json"
}

APP_NAME=$(yq '.metadata.name' "$APP_FILE")
PROJECT=$(yq '.spec.project // "default"' "$APP_FILE")
DESTINATION=$(yq '.spec.destination.server // .spec.destination.name // ""' "$APP_FILE")
[[ -n $DESTINATION ]] || fail "$APP_NAME names no destination server or name"

#
# What the application controller reads from Argo CD to build its requests. None of it carries a credential.
#
curl -fsS --retry 3 "$ARGOCD_URL/api/v1/settings" >"$WORK/settings.json" || fail "reading Argo CD's settings failed"
argocd cluster get $ARGOCD_EXTRA_OPTS "$DESTINATION" -o json >"$WORK/cluster.json"
argocd proj get $ARGOCD_EXTRA_OPTS "$PROJECT" -o json >"$WORK/project.json"
argocd repo list $ARGOCD_EXTRA_OPTS -o json >"$WORK/repos.json"
[[ -n $(yq '.info.serverVersion // ""' "$WORK/cluster.json") ]] || fail "Argo CD reports no Kubernetes version for $DESTINATION"
yq -o json -I 0 '[.[] | select(.type == "helm") | del(.connectionState)]' "$WORK/repos.json" >"$WORK/helm-repos.json"
# The controller asks the cluster which kinds are namespaced, and Argo CD's API doesn't say. So the cluster-scoped
# kinds are Kubernetes' own, those Argo CD's apps already hold with no namespace, and those of a cluster-scoped CRD
# the app renders. Any other kind is namespaced, as for the controller a kind it doesn't know is.
cat >"$WORK/cluster-kinds" <<'KINDS'
/Namespace
/Node
/PersistentVolume
/ComponentStatus
admissionregistration.k8s.io/MutatingAdmissionPolicy
admissionregistration.k8s.io/MutatingAdmissionPolicyBinding
admissionregistration.k8s.io/MutatingWebhookConfiguration
admissionregistration.k8s.io/ValidatingAdmissionPolicy
admissionregistration.k8s.io/ValidatingAdmissionPolicyBinding
admissionregistration.k8s.io/ValidatingWebhookConfiguration
apiextensions.k8s.io/CustomResourceDefinition
apiregistration.k8s.io/APIService
certificates.k8s.io/CertificateSigningRequest
certificates.k8s.io/ClusterTrustBundle
flowcontrol.apiserver.k8s.io/FlowSchema
flowcontrol.apiserver.k8s.io/PriorityLevelConfiguration
networking.k8s.io/IngressClass
networking.k8s.io/IPAddress
networking.k8s.io/ServiceCIDR
node.k8s.io/RuntimeClass
rbac.authorization.k8s.io/ClusterRole
rbac.authorization.k8s.io/ClusterRoleBinding
resource.k8s.io/DeviceClass
scheduling.k8s.io/PriorityClass
storage.k8s.io/CSIDriver
storage.k8s.io/CSINode
storage.k8s.io/StorageClass
storage.k8s.io/VolumeAttachment
storage.k8s.io/VolumeAttributesClass
KINDS
argocd app list $ARGOCD_EXTRA_OPTS -o json | yq -p json '
    [.[].status.resources // [] | .[] | {"kind": ((.group // "") + "/" + .kind), "namespaced": ((.namespace // "") != "")}] |
    group_by(.kind) | map(select(all_c(.namespaced == false)) | .[0].kind) | .[]' >>"$WORK/cluster-kinds"

# The sources other sources' value files name as $<ref>.
echo '{}' >"$WORK/refs.json"
SOURCE_COUNT=$(yq "$SOURCES | length" "$APP_FILE")
for ((i = 0; i < SOURCE_COUNT; i++)); do
    REF=$(yq "$SOURCES | .[$i].ref // \"\"" "$APP_FILE")
    [[ -n $REF ]] || continue
    REPO_URL=$(yq "$SOURCES | .[$i].repoURL" "$APP_FILE")
    REVISION=$(git_repo_revision "$REPO_URL" "$(yq "$SOURCES | .[$i].targetRevision // \"\"" "$APP_FILE")" "$(yq "$SOURCES | .[$i].chart // \"\"" "$APP_FILE")")
    REF_JSON=$(REVISION="$REVISION" REPO="$(repo_json "$REPO_URL")" yq -o json -I 0 \
        "$SOURCES | .[$i] | {\"repo\": (strenv(REPO) | from_json), \"targetRevision\": strenv(REVISION), \"chart\": (.chart // \"\")}" "$APP_FILE")
    REF_KEY="\$$REF" REF_JSON="$REF_JSON" yq -i -o json -I 0 '.[strenv(REF_KEY)] = (strenv(REF_JSON) | from_json)' "$WORK/refs.json"
done

#
# Render each source, as GetRepoObjs in Argo CD's application controller does.
#
start_repo_server
: >"$WORK/manifests.yaml"
SOURCE_LINES=()
for ((i = 0; i < SOURCE_COUNT; i++)); do
    if [[ -z $(yq "$SOURCES | .[$i] | (.path // \"\") + (.chart // \"\")" "$APP_FILE") ]]; then
        # A source with only a ref renders nothing; the repo-server skips it the same way.
        continue
    fi
    REPO_URL=$(yq "$SOURCES | .[$i].repoURL" "$APP_FILE")
    REVISION=$(git_repo_revision "$REPO_URL" "$(yq "$SOURCES | .[$i].targetRevision // \"\"" "$APP_FILE")" "$(yq "$SOURCES | .[$i].chart // \"\"" "$APP_FILE")")
    REQUEST=$(I=$i REVISION="$REVISION" REPO="$(repo_json "$REPO_URL")" yq -o json -I 0 '
        load(strenv(WORK) + "/settings.json") as $settings |
        load(strenv(WORK) + "/cluster.json") as $cluster |
        load(strenv(WORK) + "/project.json") as $project |
        {
            "repo": (strenv(REPO) | from_json),
            "revision": strenv(REVISION),
            "noCache": true,
            "noRevisionCache": true,
            "appLabelKey": ($settings.appLabelKey // ""),
            "appName": .metadata.name,
            "namespace": (.spec.destination.namespace // ""),
            "applicationSource": ('"$SOURCES"' | .[env(I)] | with(select(.helm.valuesObject != null); .helm.valuesObject |= {"raw": (to_json(0) | @base64)})),
            "repos": load(strenv(WORK) + "/helm-repos.json"),
            "kustomizeOptions": ($settings.kustomizeOptions // {} | with_entries(.key |= ((.[0:1] | downcase) + .[1:]))),
            "kubeVersion": $cluster.info.serverVersion,
            "apiVersions": ($cluster.info.apiVersions // []),
            "trackingMethod": ($settings.trackingMethod // ""),
            "helmOptions": {"valuesFileSchemes": ["https", "http"]},
            "hasMultipleSources": (.spec | has("sources")),
            "refSources": load(strenv(WORK) + "/refs.json"),
            "projectName": $project.metadata.name,
            "projectSourceRepos": ($project.spec.sourceRepos // []),
            "annotationManifestGeneratePaths": (.metadata.annotations["argocd.argoproj.io/manifest-generate-paths"] // ""),
            "installationID": ($settings.installationID // "")
        }' "$APP_FILE")
    # The request holds the token and the answer a Secret's values, so both stay in pipes and variables.
    if ! RESPONSE=$(printf '%s' "$REQUEST" | grpcurl -plaintext -max-msg-sz 268435456 \
        -import-path "$ARGOCD_PROTO_DIR" -proto reposerver/repository/repository.proto -d @ "$REPO_SERVER" repository.RepoServerService/GenerateManifest 2>&1); then
        echo "$RESPONSE" >&2
        repo_server_log
        fail "rendering source $((i + 1)) of $APP_NAME failed"
    fi
    SOURCE_LINES+=("$(printf '%s' "$RESPONSE" | yq -p json "\"# source $((i + 1)): \" + (.sourceType // \"?\") + \" $REPO_URL at $REVISION (\" + (.revision // \"\") + \")\"")")
    # Like Argo CD's own messages, leave out the cluster's API versions, a few hundred flags.
    while IFS= read -r COMMAND; do
        [[ -n $COMMAND ]] && SOURCE_LINES+=("#   $COMMAND")
    done < <(printf '%s' "$RESPONSE" | yq -p json '.commands // [] | .[]' |
        sed -E 's/( --api-versions [^ ]+)+/ <api versions removed>/')
    printf '%s' "$RESPONSE" | yq -p json -o yaml -P '.manifests // [] | .[] | from_json | split_doc' |
        MASK="$MASK" yq '
            (select(.kind == "Secret" and .apiVersion == "v1" and has("data")) | .data[]) = strenv(MASK) |
            (select(.kind == "Secret" and .apiVersion == "v1" and has("stringData")) | .stringData[]) = strenv(MASK)' >>"$WORK/manifests.yaml"
    echo "---" >>"$WORK/manifests.yaml"
done

#
# Normalize the manifests, as NormalizeTargetObjects in the controller does.
#
# A namespaced manifest with no namespace gets the app's, a cluster-scoped one loses its own, and either gets its
# tracking id again. Of manifests with one identity, the last source's is the one Argo CD keeps.
DEST_NS=$(yq '.spec.destination.namespace // ""' "$APP_FILE")
yq ea 'select(.kind == "CustomResourceDefinition" and .spec.scope == "Cluster") | .spec.group + "/" + .spec.names.kind' \
    "$WORK/manifests.yaml" >>"$WORK/cluster-kinds"
TRACKING_ID='.metadata.annotations["argocd.argoproj.io/tracking-id"]'
mkdir -p "$WORK/manifests"
declare -A FILE_OF
RENDERED=$(yq ea '[select(. != null)] | length' "$WORK/manifests.yaml")
for ((i = 0; i < RENDERED; i++)); do
    FILE="$WORK/manifests/$i.yaml"
    yq ea "[select(. != null)] | .[$i]" "$WORK/manifests.yaml" >"$FILE"
    API_VERSION=$(yq '.apiVersion // ""' "$FILE")
    GROUP=""
    [[ $API_VERSION != */* ]] || GROUP="${API_VERSION%%/*}"
    KIND=$(yq '.kind // ""' "$FILE")
    NAME=$(yq '.metadata.name // ""' "$FILE")
    NAMESPACE=$(yq '.metadata.namespace // ""' "$FILE")
    TARGET_NAMESPACE=$NAMESPACE
    if grep -qxF "$GROUP/$KIND" "$WORK/cluster-kinds"; then
        TARGET_NAMESPACE=""
    elif [[ -z $NAMESPACE ]]; then
        TARGET_NAMESPACE=$DEST_NS
    fi
    if [[ $TARGET_NAMESPACE != "$NAMESPACE" ]]; then
        if [[ -z $TARGET_NAMESPACE ]]; then
            yq -i 'del(.metadata.namespace)' "$FILE"
        else
            NS="$TARGET_NAMESPACE" yq -i '.metadata.namespace = strenv(NS)' "$FILE"
        fi
        if [[ $(yq "$TRACKING_ID // \"\"" "$FILE") != "" ]]; then
            ID="$APP_NAME:$GROUP/$KIND:$TARGET_NAMESPACE/$NAME" yq -i "$TRACKING_ID = strenv(ID)" "$FILE"
        fi
    fi
    # The controller's resource key: no API version, and an index after a generateName that stands for no name.
    KEY_NAME=$NAME
    if [[ -z $KEY_NAME ]]; then
        GENERATE_NAME=$(yq '.metadata.generateName // ""' "$FILE")
        [[ -z $GENERATE_NAME ]] || KEY_NAME="$GENERATE_NAME$i"
    fi
    FILE_OF["$GROUP|$KIND|$TARGET_NAMESPACE|$KEY_NAME"]=$FILE
done
COUNT=${#FILE_OF[@]}

#
# Print every manifest as a file Argo CD would add, ordered like the diff of an existing app.
#
echo "# $APP_NAME is new: Argo CD's repo-server rendered $COUNT manifests from the pull request."
if ((RENDERED > COUNT)); then
    echo "# $((RENDERED - COUNT)) more repeat a resource rendered after them, whose copy is the one Argo CD keeps."
fi
printf '%s\n' "${SOURCE_LINES[@]}"
while IFS='|' read -r GROUP KIND NAMESPACE NAME; do
    ID="$GROUP/$KIND $NAMESPACE/$NAME"
    echo ""
    echo "===== $ID ======"
    diff -u --label /dev/null --label "$ID" /dev/null "${FILE_OF["$GROUP|$KIND|$NAMESPACE|$NAME"]}" || true
done < <(printf '%s\n' "${!FILE_OF[@]}" | LC_ALL=C sort -t '|' -k1,1 -k2,2 -k3,3 -k4,4)

exit 10
