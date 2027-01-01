#!/usr/bin/env bash
set -euo pipefail

token=${PR_REVIEW_GITHUB_TOKEN:?PR_REVIEW_GITHUB_TOKEN is not set}
: "${PR_REVIEW_WEBHOOK_SECRET:?PR_REVIEW_WEBHOOK_SECRET is not set}"
port=${PR_REVIEW_PORT:?PR_REVIEW_PORT is not set}
state=${PR_REVIEW_STATE_DIR:?PR_REVIEW_STATE_DIR is not set}
runtime=${RUNTIME_DIRECTORY:-/run/pr-review}
api=https://api.github.com

github() {
  printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' \
    "$token" | curl -sS -K - "$@"
}

log() { printf 'pr-review-sweep: %s\n' "$*"; }
warn() { printf 'pr-review-sweep: %s\n' "$*" >&2; }

# Deliver the same signed payload GitHub would send, so the sweep feeds the
# webhook's fast path instead of running a review in its own one-shot cgroup.
dispatch() {
  local repo=$1 number=$2 head=$3 base=$4 author=$5 author_type=$6 payload sig
  payload=$(jq -n --arg repo "$repo" --argjson number "$number" --arg head "$head" \
    --arg base "$base" --arg author "$author" --arg author_type "$author_type" '
    {action: "synchronize", number: $number,
     pull_request: {draft: false, head: {sha: $head}, base: {sha: $base}, user: {login: $author, type: $author_type}},
     repository: {full_name: $repo}}')
  sig=$(printf '%s' "$payload" | python3 -c 'import hashlib, hmac, os, sys; print(hmac.new(os.environ["PR_REVIEW_WEBHOOK_SECRET"].encode(), sys.stdin.buffer.read(), hashlib.sha256).hexdigest())')
  curl -fsS -o /dev/null -m 10 -X POST "http://127.0.0.1:$port/hooks/pr-review" \
    -H "Content-Type: application/json" \
    -H "X-GitHub-Event: pull_request" \
    -H "X-Hub-Signature-256: sha256=$sig" \
    --data-binary "$payload"
}

login=$(github "$api/user" | jq -r '.login // empty')
[[ -n $login ]] || { warn "cannot read the token owner"; exit 1; }

for repo in ${PR_REVIEW_REPOS:-}; do
  slug=${repo//\//-}
  while IFS=$'\t' read -r number head base author author_type; do
    reviews_json=$(github "$api/repos/$repo/pulls/$number/reviews?per_page=100")
    reviewed=$(jq -r --arg sha "$head" --arg login "$login" '
      any(.[]; .commit_id == $sha
               and ((.user.login // "") | ascii_downcase) == ($login | ascii_downcase))' <<<"$reviews_json")
    if [ "$reviewed" = true ]; then
      conflict_reported=$(jq -r --arg sha "$head" --arg login "$login" '
        [ .[] | select(.commit_id == $sha
                       and ((.user.login // "") | ascii_downcase) == ($login | ascii_downcase)) ] as $mine
        | (([$mine[] | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED") ] | last.state // "") == "CHANGES_REQUESTED")
          or any($mine[]; (.body // "") | (contains("merge conflicts with") or contains("cannot be merged cleanly into")))' <<<"$reviews_json")
      [ "$conflict_reported" = true ] && continue
      mergeable=$(github "$api/repos/$repo/pulls/$number" | jq -r 'if .mergeable == false then "false" else "true" end')
      [ "$mergeable" = false ] || continue
    fi

    lock=$runtime/pr-$slug-$number.lock
    if [[ -d $runtime ]]; then
      exec 9>"$lock"
      if ! flock -n 9; then
        exec 9>&-
        log "$repo#$number at ${head:0:8} is already being reviewed"
        continue
      fi
      exec 9>&-
    fi

    marker=$state/backoff/$slug-$number.json
    if [[ -f $marker ]]; then
      read -r failed_head failed_at < <(jq -r '[.head // "", (.finished_at // 0)] | @tsv' "$marker" 2>/dev/null || true)
      age=$(($(date +%s) - ${failed_at:-0}))
      if [[ ${failed_head:-} == "$head" ]] && ((age < 900)); then
        log "$repo#$number $head failed ${age}s ago; waiting before retry"
        continue
      fi
    fi

    log "$repo#$number at ${head:0:8} has no reviewer review; dispatching"
    if dispatch "$repo" "$number" "$head" "$base" "$author" "$author_type"; then
      log "dispatched $repo#$number at ${head:0:8}"
    else
      warn "cannot reach the webhook for $repo#$number"
    fi
  done < <(github "$api/repos/$repo/pulls?state=open&per_page=100" |
    jq -r '
      .[] | select(.draft == false
                   and ((.user.type // "User") != "Bot")
                   and ((.user.login // "") | endswith("[bot]") | not))
           | [.number, .head.sha, .base.sha, .user.login, (.user.type // "User")] | @tsv')
done
