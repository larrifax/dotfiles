#!/usr/bin/env bash
#
# Deletes all local branches that were squashed and merged
# Adapted from https://github.com/not-an-aardvark/git-delete-squashed
#
VERBOSE=0
POSITIONAL=()
for arg in "$@"; do
    case "$arg" in
        --verbose|-v) VERBOSE=1 ;;
        *) POSITIONAL+=("$arg") ;;
    esac
done

TARGET=${POSITIONAL[0]:-$(git main-branch)}

squashMerged() {
    local mergeBase
    mergeBase=$(git merge-base $TARGET "$1")
    [[ $(git cherry $TARGET $(git commit-tree -p "$mergeBase" -m _ $(git rev-parse "$1^{tree}"))) == "-"* ]]
}

# Stacked branches and local copies older than what merged fail the patch-id test, but are still
# contained in the merged PR head.
inMergedPr() {
    local name oid number cherry
    while read -r name oid number; do
        [[ $name == "$1" ]] || continue
        # A missing PR head or a failed cherry must never count as contained
        git cat-file -e "$oid^{commit}" 2>/dev/null && cherry=$(git cherry "$oid" "$1") || continue
        if ! grep -q '^+' <<< "$cherry"; then
            [[ $VERBOSE -eq 1 ]] && echo "$1 is contained in merged PR #$number"
            return 0
        fi
    done <<< "$mergedPrs"
    return 1
}

deleteBranch() {
    local worktree
    worktree=$(git worktree list --porcelain |
        awk -v b="refs/heads/$1" '
            /^worktree / { path = substr($0, 10) }
            $0 == "branch " b { print path; exit }')
    if [[ -n $worktree ]]; then
        [[ $VERBOSE -eq 1 ]] && echo "Removing worktree $worktree for $1 ..."
        git worktree remove "$worktree" || return
    fi
    git branch -D "$1"
}

echo "Pruning local branches that were squashed and merged onto $TARGET..."

git checkout -q $TARGET || exit 1

remaining=()
while read -r branch; do
    [[ $branch == "$TARGET" ]] && continue
    [[ $VERBOSE -eq 1 ]] && echo "Checking $branch ..."
    if squashMerged "$branch"; then deleteBranch "$branch"; else remaining+=("$branch"); fi
done < <(git for-each-ref refs/heads/ "--format=%(refname:short)")

(( ${#remaining[@]} )) || exit 0

# One GraphQL request for the PRs of just the remaining branches merged into $TARGET from this repo
# (not forks), newest first, as "branch oid number" lines
query=$(printf '%s\n' "${remaining[@]}" | jq -Rrs '
    split("\n")[:-1] | to_entries
    | map("b\(.key): pullRequests(headRefName: \(.value | @json), baseRefName: $base, states: MERGED, first: 10, orderBy: {field: CREATED_AT, direction: DESC}) { nodes { headRefName headRefOid number isCrossRepository } }")
    | "query($owner: String!, $repo: String!, $base: String!) { repository(owner: $owner, name: $repo) { \(join(" ")) } }"')
mergedPrs=$(gh api graphql -f query="$query" -F owner='{owner}' -F repo='{repo}' -f base="$TARGET" \
    --jq '.data.repository[].nodes[] | select(.isCrossRepository | not) | "\(.headRefName) \(.headRefOid) \(.number)"') || {
    echo "gh unavailable; skipping the merged-PR check"
    exit 0
}

# Fetch every PR head that is missing locally in one round trip
missing=()
while read -r name oid number; do
    [[ -n $oid ]] && ! git cat-file -e "$oid^{commit}" 2>/dev/null && missing+=("pull/$number/head")
done <<< "$mergedPrs"
if (( ${#missing[@]} )); then
    git fetch -q origin "${missing[@]}" || echo "Fetching merged PR heads failed; keeping their branches" >&2
fi

for branch in "${remaining[@]}"; do
    if inMergedPr "$branch"; then deleteBranch "$branch"; fi
done
