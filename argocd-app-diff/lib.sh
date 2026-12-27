# shellcheck shell=bash
# Helpers shared by show-app-diff.sh and render-new-app.sh. Source it, don't run it.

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

# A source of this repo aimed at the PR's base renders at the PR branch. So does one at HEAD, or with no
# revision, when the base is the default branch or integration/*, which merges into the default branch later.
# Any other keeps its revision, or HEAD.
function git_repo_revision() {
    local repo_url=$1
    local revision=$2
    local chart=$3
    [[ "$revision" != "null" ]] || revision=""
    [[ -z "$chart" || "$chart" = "null" ]] || { echo $revision; return; }
    local branch=${revision#refs/heads/}
    if is_self_repo $repo_url; then
        if [[ "$branch" = "$BASE_REF" ]] || [[ ( "$BASE_REF" = "$DEFAULT_BRANCH" || "$BASE_REF" = integration/* ) && ( -z "$branch" || "$branch" = "HEAD" ) ]]; then
            revision="$HEAD_REF"
        fi
    fi
    echo ${revision:-HEAD}
}
