#!/usr/bin/env bash
# Triggered by the GitHub pull_request webhook. Re-execs itself in the
# background because GitHub times out the delivery after ten seconds while a
# review takes minutes; the webhook server then answers 200 immediately.
set -euo pipefail
# The host's global git config rewrites github.com https URLs to SSH; the
# service has no key and fetches public repositories over https.
export GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0

state=${PR_REVIEW_STATE_DIR:?PR_REVIEW_STATE_DIR is not set}
if [[ ${PR_REVIEW_DETACHED:-0} != 1 ]]; then
  export PR_REVIEW_DETACHED=1
  mkdir -p "$state"
  setsid --fork "$0" "$@" >>"$state/runner.log" 2>&1 </dev/null || true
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
mkdir -p "$state/repos" "$state/work" "$state/out" "$state/done"
exec 9>"$state/lock"
flock -w 7200 9 || { echo "pr-review: lock timeout" >&2; exit 1; }
[[ -e "$state/done/$slug-$head" ]] && exit 0

mirror=$state/repos/$slug.git
[[ -d $mirror ]] || git init -q --bare "$mirror"
git -C "$mirror" fetch -q --no-tags "https://github.com/$repo.git" \
  "+$head:refs/review/head" "+$base:refs/review/base"

worktree=$state/work/$slug-$number-$head
git -C "$mirror" worktree prune
rm -rf "$worktree"
git -C "$mirror" worktree add -q --detach "$worktree" "$head"
git -C "$mirror" diff "$base...$head" >"$worktree/.pr.diff"

out=$state/out/$slug-$number-$head
rm -rf "$out"
mkdir -p "$out"
prompt="Review this pull request now. The unified diff against the base commit is .pr.diff in the current directory. Read AGENTS.md and the guides it points at, then write findings.json in the current directory exactly as your instructions require."

set +e
(
  cd "$worktree"
  timeout "${PR_REVIEW_TIMEOUT:-2400}" maki -p --exit-on-done --output-format text \
    --model "${PR_REVIEW_MODEL:-llm-labile-cc/gemini-4-argon}" \
    --append-system-prompt "$(cat "${PR_REVIEW_PROMPT:?}")" \
    --allowed-tools read,grep,glob,list,write \
    --max-turns 60 --max-budget-usd 3 \
    "$prompt"
) >"$out/agent.out" 2>"$out/agent.err"
agent_rc=$?
set -e
if [[ $agent_rc -ne 0 ]]; then
  echo "pr-review: agent exited $agent_rc" >&2
  exit 1
fi

findings=$worktree/findings.json
[[ -s $findings ]] || { echo "pr-review: agent wrote no findings.json" >&2; exit 1; }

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
' "$findings" >"$out/review.json"

blocking=$(jq '[.findings[] | select(.severity == "P0" or .severity == "P1")] | length' "$out/review.json")
event=APPROVE
if [[ $blocking -gt 0 || $(jq -r '.verdict' "$out/review.json") == request_changes ]]; then
  event=REQUEST_CHANGES
fi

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
' "$out/review.json" >"$out/body.md"

payload=$out/payload.json
jq -n --arg sha "$head" --arg event "$event" --rawfile body "$out/body.md" \
  '{commit_id: $sha, event: $event, body: $body}' >"$payload"

code=$(curl -sS -o "$out/response.json" -w '%{http_code}' -X POST \
  -H "Authorization: Bearer ${PR_REVIEW_GITHUB_TOKEN:?}" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  --data @"$payload" \
  "https://api.github.com/repos/$repo/pulls/$number/reviews")
if [[ $code != 200 && $code != 201 ]]; then
  echo "pr-review: POST review returned $code" >&2
  cat "$out/response.json" >&2
  exit 1
fi

touch "$state/done/$slug-$head"
git -C "$mirror" worktree remove --force "$worktree" || true
find "$state/out" -mindepth 1 -maxdepth 1 -mtime +14 -exec rm -rf {} +
find "$state/done" -type f -mtime +14 -delete
