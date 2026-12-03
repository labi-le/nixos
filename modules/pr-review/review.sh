#!/usr/bin/env bash
# Triggered by the GitHub pull_request webhook. Re-execs itself in the background
# because GitHub times out the delivery after ten seconds while a review takes
# minutes; the webhook server answers 200 immediately. Everything this script and
# the agent print goes to journald, and every intermediate file lives under the
# service's /run directory, so a review leaves nothing behind on disk except the
# bare clone cache.
set -euo pipefail
# The host's global git config rewrites github.com https URLs to SSH; the
# service has no key and fetches public repositories over https.
export GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0

state=${PR_REVIEW_STATE_DIR:?PR_REVIEW_STATE_DIR is not set}
runtime=${RUNTIME_DIRECTORY:-/run/pr-review}

if [[ ${PR_REVIEW_DETACHED:-0} != 1 ]]; then
  export PR_REVIEW_DETACHED=1
  # The webhook captures the command's stdout into a pipe and logs it only when
  # the command exits, so a detached child that inherits it would hide the whole
  # review until the end. systemd-cat forwards the child's stdout/stderr to
  # journald line by line, and its own streams go nowhere.
  setsid --fork /run/current-system/sw/bin/systemd-cat -t pr-review -- \
    "$0" "$@" </dev/null >/dev/null 2>&1 || true
  exit 0
fi

action=$1 number=$2 draft=$3 head=$4 base=$5 author=$6 repo=$7

case " ${PR_REVIEW_REPOS:-} " in
  *" $repo "*) ;;
  *) exit 0 ;;
esac
[[ $author == "${PR_REVIEW_AUTHOR:-int8-ptr}" ]] || exit 0
[[ $draft == "false" ]] || exit 0
case $action in
  opened | synchronize | reopened | ready_for_review) ;;
  *) exit 0 ;;
esac

slug=${repo//\//-}
mirror=$state/repos/$slug.git
mkdir -p "$state/repos"
exec 9>"$runtime/lock"
flock -w 7200 9 || { echo "pr-review: lock timeout" >&2; exit 1; }

token=${PR_REVIEW_GITHUB_TOKEN:?PR_REVIEW_GITHUB_TOKEN is not set}
api=https://api.github.com
github() {
  curl -sS -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

login=$(github "$api/user" | jq -r '.login // empty')
[[ -n $login ]] || { echo "pr-review: cannot read the token owner" >&2; exit 1; }
if github "$api/repos/$repo/pulls/$number/reviews?per_page=100" |
  jq -e --arg sha "$head" --arg login "$login" \
    'any(.[]; .commit_id == $sha and ((.user.login // "") | ascii_downcase) == ($login | ascii_downcase))' >/dev/null; then
  echo "pr-review: $repo#$number $head already reviewed by $login"
  exit 0
fi

run=$runtime/$slug-$number-$head
rm -rf "$run"
mkdir -p "$run"

[[ -d $mirror ]] || git init -q --bare "$mirror"
git -C "$mirror" fetch -q --no-tags "https://github.com/$repo.git" \
  "+$head:refs/review/head" "+$base:refs/review/base"

worktree=$run/work
git -C "$mirror" worktree prune
git -C "$mirror" worktree add -q --detach "$worktree" "$head"
git -C "$mirror" diff "$base...$head" >"$worktree/.pr.diff"

export PR_REVIEW_FINDINGS=$run/findings.json
prompt="Review this pull request now. The unified diff against the base commit is .pr.diff in the current directory. Read AGENTS.md and the guides it points at, then write findings JSON to $PR_REVIEW_FINDINGS exactly as your instructions require."

echo "pr-review: reviewing $repo#$number at $head ($(wc -c <"$worktree/.pr.diff") bytes of diff)"
set +e
(
  cd "$worktree"
  timeout "${PR_REVIEW_TIMEOUT:-2400}" maki -p --exit-on-done --output-format stream-json \
    --model "${PR_REVIEW_MODEL:-llm-labile-cc/gemini-4-argon}" \
    --append-system-prompt "$(cat "${PR_REVIEW_PROMPT:?}")" \
    --allowed-tools read,grep,glob,list,write \
    --max-turns 60 --max-budget-usd 3 \
    "$prompt"
)
agent_rc=$?
set -e
if [[ $agent_rc -ne 0 ]]; then
  echo "pr-review: agent exited $agent_rc" >&2
  exit 1
fi

findings=$PR_REVIEW_FINDINGS
[[ -s $findings ]] || { echo "pr-review: agent wrote no findings" >&2; exit 1; }

jq --rawfile diff "$worktree/.pr.diff" '
  {
    summary: (.summary // ""),
    verdict: (.verdict // "approve"),
    findings: [
      (.findings // [])[]
      | . as $f
      | select(($diff | contains("+++ b/" + $f.file)))
    ]
  }
' "$findings" >"$run/review.json"

blocking=$(jq '[.findings[] | select(.severity == "P0" or .severity == "P1")] | length' "$run/review.json")
event=APPROVE
if [[ $blocking -gt 0 || $(jq -r '.verdict' "$run/review.json") == request_changes ]]; then
  event=REQUEST_CHANGES
fi

body=$run/body.md
jq -r '
  ([.summary | select(. != "")])
  + [
      .findings[]
      | "\n#### " + .severity + " — `" + .file
        + (if .line then ":" + (.line | tostring) else "" end)
        + "`\n" + .claim
        + (if (.evidence // "") != "" then "\n\n> " + .evidence else "" end)
    ]
  | join("\n")
' "$run/review.json" >"$body"

payload=$run/payload.json
jq -n --arg sha "$head" --arg event "$event" --rawfile body "$body" \
  '{commit_id: $sha, event: $event, body: $body}' >"$payload"

response=$run/response.json
code=$(github -o "$response" -w '%{http_code}' -X POST --data @"$payload" \
  "$api/repos/$repo/pulls/$number/reviews")
if [[ $code != 200 && $code != 201 ]]; then
  echo "pr-review: POST review returned $code" >&2
  cat "$response" >&2
  exit 1
fi

echo "pr-review: $event posted for $repo#$number at $head ($(jq '.findings | length' "$run/review.json") finding(s))"
git -C "$mirror" worktree remove --force "$worktree" || true
rm -rf "$run"
