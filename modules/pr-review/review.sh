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
current=$(github "$api/repos/$repo/pulls/$number" | jq -r '.head.sha // empty')
if [[ -n $current && $current != "$head" ]]; then
  echo "pr-review: $repo#$number head moved to $current; skipping stale $head"
  exit 0
fi
if github "$api/repos/$repo/pulls/$number/reviews?per_page=100" |
  jq -e --arg sha "$head" --arg login "$login" \
    'any(.[]; .commit_id == $sha and ((.user.login // "") | ascii_downcase) == ($login | ascii_downcase))' >/dev/null; then
  echo "pr-review: $repo#$number $head already reviewed by $login"
  exit 0
fi

run=$runtime/$slug-$number-$head
rm -rf "$run"
mkdir -p "$run"
# A failed run must not leave its worktree or findings behind on the tmpfs.
trap 'git -C "$mirror" worktree prune >/dev/null 2>&1 || true; rm -rf "$run"' EXIT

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
agent_rc=1
for attempt in 1 2 3; do
  rm -f "$PR_REVIEW_FINDINGS"
  set +e
  (
    cd "$worktree"
    timeout "${PR_REVIEW_TIMEOUT:-2400}" maki -p --exit-on-done --output-format stream-json \
      --model "${PR_REVIEW_MODEL:-llm-labile-cc/gemini-4-neon-medium}" \
      --append-system-prompt "$(cat "${PR_REVIEW_PROMPT:?}")" \
      --allowed-tools read,grep,glob,list,write \
      --max-turns 60 \
      "$prompt"
  )
  agent_rc=$?
  set -e
  if [[ $agent_rc -eq 0 && -s $PR_REVIEW_FINDINGS ]]; then break; fi
  echo "pr-review: attempt $attempt failed (exit $agent_rc)" >&2
  case $attempt in 1) sleep 20 ;; 2) sleep 90 ;; esac
done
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
# Right-side ("new file") line numbers present in the diff, so every inline
# comment anchors to a line GitHub can attach it to; anything else stays in the
# review body.
jq -R -n --rawfile diff "$worktree/.pr.diff" '
  ($diff | split("\n")) as $lines
  | reduce range(0; $lines | length) as $i (
      {file: null, next: 0, anchors: {}};
      $lines[$i] as $text
      | if ($text | startswith("diff --git ")) then
          .file = null | .next = 0
        elif ($text | startswith("+++ b/")) then
          .file = ($text | ltrimstr("+++ b/")) | .next = 0
        elif ($text | test("^@@ -[0-9]+(,[0-9]+)? \\+[0-9]+")) then
          .next = ($text | capture("\\+(?<n>[0-9]+)").n | tonumber)
        elif ($text == "" or ($text | startswith("\\"))) then .
        elif .file != null and .next > 0 then
          if ($text | startswith("-")) then .
          else
            (.anchors["\(.file):\(.next)"] = true) | .next += 1
          end
        else . end)
  | .anchors
' >"$run/anchors.json"

jq -n --slurpfile anchors "$run/anchors.json" --slurpfile review "$run/review.json" '
  def anchor($set; $file; $line):
    first(($line, $line + 1, $line - 1, $line + 2, $line - 2, $line + 3, $line - 3)
          | select($set["\($file):\(.)"] != null)) // null;
  ($anchors[0] // {}) as $set
  | [ $review[0].findings[]
      | . as $f
      | {f: $f,
         at: (if $f.line != null then anchor($set; $f.file; $f.line) else null end)} ] as $rows
  | {
      comments: [
        $rows[] | select(.at != null)
        | {path: .f.file, line: .at, side: "RIGHT",
           body: ("**" + .f.severity + "**\n\n" + (.f.claim | rtrimstr("\n"))
                  + (if (.f.evidence // "") != "" then "\n\n```\n" + (.f.evidence | rtrimstr("\n")) + "\n```" else "" end))}
      ],
      body: ([ $review[0].summary | select(. != "") ]
             + [ $rows[] | select(.at == null)
                 | "\n#### " + .f.severity + " — `" + .f.file
                   + (if .f.line then ":" + (.f.line | tostring) else "" end)
                   + "`\n" + (.f.claim | rtrimstr("\n"))
                   + (if (.f.evidence // "") != "" then "\n\n```\n" + (.f.evidence | rtrimstr("\n")) + "\n```" else "" end) ]
             | join("\n"))
    }
' >"$run/render.json"
jq -r '.body' "$run/render.json" >"$body"

payload=$run/payload.json
jq -n --arg sha "$head" --arg event "$event" --slurpfile render "$run/render.json" \
  '{commit_id: $sha, event: $event, body: $render[0].body, comments: $render[0].comments}' >"$payload"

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
