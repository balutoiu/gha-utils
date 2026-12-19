# shellcheck shell=bash
# Helpers shared by the scripts here. Source it, don't run it.

# Reduce a GitHub repo URL to "owner/repo".
function github_repo_name() {
    echo $1 | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##; s#/$##' | tr '[:upper:]' '[:lower:]'
}

# The repo under review, the branch under review and the branch it merges into.
SELF_REPO=$(github_repo_name "${GITHUB_REPOSITORY:-$(git remote get-url origin)}")
HEAD_REF="${GITHUB_HEAD_REF:-$(git branch --show-current)}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:-$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null | sed 's#^origin/##')}"
BASE_REF="${GITHUB_BASE_REF:-${DEFAULT_BRANCH}}"

function is_self_repo() {
    [[ "$(github_repo_name $1)" = "$SELF_REPO" ]]
}

# A source of this repo aimed at the PR's base renders at the PR branch; any other keeps its revision, or HEAD.
function git_repo_revision() {
    local repo_url=$1
    local revision=$2
    local chart=$3
    [[ "$revision" != "null" ]] || revision=""
    [[ -z "$chart" || "$chart" = "null" ]] || { echo $revision; return; }
    local branch=${revision#refs/heads/}
    if is_self_repo $repo_url; then
        if [[ "$branch" = "$BASE_REF" ]] || [[ "$BASE_REF" = "$DEFAULT_BRANCH" && ( -z "$branch" || "$branch" = "HEAD" ) ]]; then
            revision="$HEAD_REF"
        fi
    fi
    echo ${revision:-HEAD}
}

# Check out one revision of a repo: git_tree <url> <revision> <dir>
function git_tree() {
    mkdir -p "$3"
    git -C "$3" init -q
    git -C "$3" -c credential.helper='!gh auth git-credential' fetch -q --depth 1 "$1" "$2" || return
    git -C "$3" checkout -q FETCH_HEAD
}

# Print "<cluster>/<app>" for each app file in a checkout. It fails on a file with no app name, which would read as a deletion.
function app_names() (
    set -o pipefail
    for APP_FILE in "$1"/argo-cd/apps/*/*.yaml; do
        [[ -f $APP_FILE ]] || continue
        NAME=$(yq -e '.metadata.name' "$APP_FILE") || exit 1
        echo "$(basename "$(dirname "$APP_FILE")")/$NAME"
    done | sort -u
)
