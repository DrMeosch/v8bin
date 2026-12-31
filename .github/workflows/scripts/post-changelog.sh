#!/bin/sh
# For every PR merged by the pushed commits, appends its Changelog lines to the
# open "Changelog" issue, creating and pinning it if missing. Idempotent per PR
# through a hidden marker comment, so a failed run can simply be re-run.
# Env: GH_REPO PUSHED_SHAS SERVER_URL (and GH_TOKEN for gh).
set -eu

dir="$(dirname "$0")"

# Prints the oldest open bot-authored "Changelog" issue number, if any.
oldest_issue() {
  gh issue list --state open --limit 100 --author 'github-actions[bot]' --json number,title \
    --jq '[.[] | select(.title == "Changelog") | .number] | min // empty'
}

# post PR_NUMBER PR_URL MERGE_SHA MERGED_AT
post() {
  marker="<!-- changelog-feed pr=$1 -->"

  body="$(gh api "repos/$GH_REPO/pulls/$1" --jq '.body // ""')"
  entry="$(printf '%s' "$body" | sh "$dir/changelog-entry.sh" \
    "${4%%T*}" "$2" "$SERVER_URL/$GH_REPO/commit/$3")"
  if [ -z "$entry" ]; then
    echo "No changelog lines in PR #$1, skipping."
    return 0
  fi

  issue="$(oldest_issue)"
  if [ -z "$issue" ]; then
    url="$(gh issue create --title Changelog \
      --body 'Running log of the Changelog lines of merged pull requests, one comment per PR.')"
    created="${url##*/}"
    # Concurrent first runs may each create an issue: keep the oldest, close ours.
    issue="$(oldest_issue)"
    if [ "$issue" != "$created" ]; then
      gh issue close "$created" --reason "not planned" --comment "Duplicate of #$issue."
    else
      # Pinning needs the GraphQL API and may be refused for this token; the log still works.
      node_id="$(gh api "repos/$GH_REPO/issues/$issue" --jq .node_id)"
      # shellcheck disable=SC2016 # $id is a GraphQL variable
      gh api graphql -f query='mutation($id: ID!) { pinIssue(input: {issueId: $id}) { issue { number } } }' \
        -f id="$node_id" >/dev/null || echo "::warning::Could not pin issue #$issue; pin it manually."
    fi
  fi

  # Only the bot's own comments count, and only their first line, so a stranger cannot forge a marker.
  if gh api --paginate "repos/$GH_REPO/issues/$issue/comments" \
    --jq '.[] | select(.user.login == "github-actions[bot]") | .body | split("\n")[0]' | grep -qxF -- "$marker"; then
    echo "PR #$1 is already in issue #$issue, skipping."
    return 0
  fi
  printf '%s\n%s\n' "$marker" "$entry" | gh issue comment "$issue" --body-file -
}

for sha in $PUSHED_SHAS; do
  # A PR is posted for its merge commit only (squash and rebase merges included), not for each of its commits.
  merged="$(gh api "repos/$GH_REPO/commits/$sha/pulls" \
    --jq ".[] | select(.merged_at != null and .merge_commit_sha == \"$sha\") | \"\(.number) \(.html_url) \(.merged_at)\"")"
  [ -n "$merged" ] || continue
  while read -r number url merged_at <&3; do
    post "$number" "$url" "$sha" "$merged_at"
  done 3<<EOT
$merged
EOT
done
