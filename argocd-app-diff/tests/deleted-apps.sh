#!/usr/bin/env bash
# Runs post-gh-pr-diff-comment.sh on a local repo, with gh and argocd stubbed, and checks what it posts for deleted apps.
set -euo pipefail

ACTION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export STUB="$TMP/stub" COMMENTS="$TMP/comments"
mkdir -p "$STUB" "$TMP/bin"

cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "pr diff") cat "$STUB/changed" ;;
    "pr comment") [[ ! -e "$STUB/comment-fails" ]] && cat "$5" >> "$COMMENTS" ;;
    "auth git-credential") ;;
    *) echo "unexpected: gh $*" >&2; exit 1 ;;
esac
EOF
cat > "$TMP/bin/argocd" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "app list") cat "$STUB/known" ;;
    "app get") cat "$STUB/$5.json" ;;
    "app diff") ;;
    *) echo "unexpected: argocd $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP"/bin/*

export PATH="$TMP/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GITHUB_REPOSITORY=o/r GITHUB_HEAD_REF=pr GITHUB_BASE_REF=main DEFAULT_BRANCH=main ARGOCD_APP_DIFF_CLUSTERS="one two"
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="url.file://$TMP/origin.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r
export GIT_CONFIG_KEY_1=init.defaultBranch GIT_CONFIG_VALUE_1=main

function app() {
    mkdir -p "argo-cd/apps/$1"
    printf 'kind: Application\nmetadata:\n  name: %s\nspec:\n  source:\n    repoURL: https://github.com/o/r\n    path: x\n' "$3" > "argo-cd/apps/$1/$2.yaml"
}

# scenario <name>: run the script on a shallow checkout of the merge of branch pr, as actions/checkout leaves it.
function scenario() {
    echo "== $1"
    git add -A && git commit -qm pr --allow-empty
    git diff --name-only main pr > "$STUB/changed"
    git checkout -q main && git commit -q --allow-empty -m "main moves on"
    git checkout -q -B merge main && git merge -q --no-ff -m merge pr
    rm -rf "$TMP/checkout" "$COMMENTS"
    touch "$COMMENTS"
    git clone -q --depth 1 -b merge "file://$TMP/origin" "$TMP/checkout"
    RC=0
    (cd "$TMP/checkout" && "$ACTION_DIR/post-gh-pr-diff-comment.sh" 1) > "$TMP/out" 2>&1 || RC=$?
    git checkout -q -B pr main
}

function fail() {
    echo "FAILED: $1"
    cat "$TMP/out" "$COMMENTS"
    exit 1
}
function exits() { [[ $RC -eq $1 ]] || fail "exit code $RC, not $1"; }
function posts() { grep -qF -- "$1" "$COMMENTS" || fail "no comment has: $1"; }
function posts_no() { ! grep -qF -- "$1" "$COMMENTS" || fail "a comment has: $1"; }

git init -q "$TMP/origin" && cd "$TMP/origin"
for a in db kept moved orphan unknown; do app one "$a" "$a"; done
app other skipped skipped
git add -A && git commit -qm base && git checkout -q -b pr
printf 'argocd/%s\n' db kept moved orphan > "$STUB/known"
cat > "$STUB/db.json" <<'EOF'
{"metadata": {"finalizers": ["resources-finalizer.argocd.argoproj.io"]}, "status": {"resources": [
  {"version": "v1", "kind": "Service", "namespace": "ns", "name": "web"},
  {"group": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "reader"},
  {"group": "postgresql.cnpg.io", "kind": "Cluster", "namespace": "ns", "name": "postgres"}]}}
EOF
echo '{"metadata": {}, "status": {"resources": [{"kind": "PersistentVolumeClaim", "namespace": "ns", "name": "data"}]}}' > "$STUB/orphan.json"

git rm -q argo-cd/apps/one/{db,orphan,unknown}.yaml argo-cd/apps/other/skipped.yaml
git mv argo-cd/apps/one/moved.yaml argo-cd/apps/one/renamed-file.yaml
echo '# change' >> argo-cd/apps/one/kept.yaml
scenario "deleted apps"
exits 0
# shellcheck disable=SC2016 # Markdown backticks
{
    posts '### `one/db`'
    posts '- `Cluster.postgresql.cnpg.io ns/postgres`'
    posts_no '- `Service ns/web`'
    posts 'ClusterRole.rbac.authorization.k8s.io reader'
    posts 'its 3 live objects'
    posts 'leaves its 1 objects running'
    posts "Argo CD doesn't have \`unknown\`"
    posts_no 'skipped'
    posts_no '### `one/moved`'
    posts '`argo-cd/apps/one/kept.yaml`'
}

app one kept new-name
echo '{"metadata": {}, "status": {}}' > "$STUB/kept.json"
git rm -q --cached argo-cd/apps/one/kept.yaml
scenario "an app renamed in place"
# shellcheck disable=SC2016
posts '### `one/kept`'

git checkout -q -B pr main && echo text > README.md
scenario "no app changed"
exits 0
[[ ! -s $COMMENTS ]] || fail "it posted a comment"
grep -q "No changes to Argo CD application files" "$TMP/out" || fail "it doesn't say that nothing changed"

git rm -q argo-cd/apps/one/db.yaml && mv "$STUB/db.json" "$STUB/db.off"
scenario "Argo CD can't be read"
exits 1
mv "$STUB/db.off" "$STUB/db.json"

git rm -q argo-cd/apps/one/db.yaml && touch "$STUB/comment-fails"
scenario "the comment can't be posted"
exits 1
rm "$STUB/comment-fails"

echo 'kind: Application' > argo-cd/apps/one/db.yaml
scenario "an app file with no name"
exits 1
posts_no 'Deleted'

echo "All scenarios pass."
