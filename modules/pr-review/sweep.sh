#!/usr/bin/env bash
set -euo pipefail

token=${PR_REVIEW_GITHUB_TOKEN:?PR_REVIEW_GITHUB_TOKEN is not set}
runner=${PR_REVIEW_RUNNER:?PR_REVIEW_RUNNER is not set}
api=https://api.github.com

github() {
  curl -sS -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

login=$(github "$api/user" | jq -r '.login // empty')
[[ -n $login ]] || { echo "pr-review-sweep: cannot read the token owner" >&2; exit 1; }

for repo in ${PR_REVIEW_REPOS:-}; do
  github "$api/repos/$repo/pulls?state=open&per_page=100" |
    jq -r '.[] | select(.draft == false)
           | [.number, .head.sha, .base.sha, .user.login] | @tsv' |
    while IFS=$'\t' read -r number head base author; do
      reviewed=$(github "$api/repos/$repo/pulls/$number/reviews?per_page=100" |
        jq -r --arg sha "$head" --arg login "$login" \
          'any(.[]; .commit_id == $sha
                   and ((.user.login // "") | ascii_downcase) == ($login | ascii_downcase))')
      [[ $reviewed == true ]] && continue
      echo "pr-review-sweep: $repo#$number at ${head:0:8} has no reviewer review; dispatching"
      "$runner" synchronize "$number" false "$head" "$base" "$author" "$repo" &
    done
    wait || true
done
