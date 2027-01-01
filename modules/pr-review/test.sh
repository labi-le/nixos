#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C.UTF-8

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0

assert_eq() {
  local label=$1 got=$2 want=$3
  if [[ $got == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL: %s\n  got:  %s\n  want: %s\n' "$label" "$got" "$want" >&2
  fi
}

assert_contains() {
  local label=$1 haystack=$2 needle=$3
  if [[ $haystack == *"$needle"* ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL: %s\n  missing: %s\n  in:      %s\n' "$label" "$needle" "$haystack" >&2
  fi
}

setup_fixture() {
  local root=$1
  mkdir -p "$root/bin" "$root/state" "$root/runtime" "$root/home/.config/maki" "$root/remote" "$root/api"

  git init -q --bare "$root/remote/owner/repo.git"
  git init -q "$root/seed"
  git -C "$root/seed" config user.email test@example.com
  git -C "$root/seed" config user.name test
  printf 'line1\nline2\nline3\n' >"$root/seed/CHANGELOG.md"
  printf 'fn main() {}\n' >"$root/seed/main.rs"
  git -C "$root/seed" add CHANGELOG.md main.rs
  git -C "$root/seed" commit -q -m 'init: base'
  git -C "$root/seed" branch -M main
  git -C "$root/seed" push -q "$root/remote/owner/repo.git" main
  BASE0=$(git -C "$root/seed" rev-parse HEAD)

  git -C "$root/seed" checkout -q -b pr-conflict "$BASE0"
  printf 'line1\npr-entry\nline2\nline3\n' >"$root/seed/CHANGELOG.md"
  git -C "$root/seed" add CHANGELOG.md
  git -C "$root/seed" commit -q -m 'pr: update changelog'
  git -C "$root/seed" push -q "$root/remote/owner/repo.git" pr-conflict
  HEAD_CONFLICT=$(git -C "$root/seed" rev-parse HEAD)

  git -C "$root/seed" checkout -q main
  printf 'line1\nmain-entry\nline2\nline3\n' >"$root/seed/CHANGELOG.md"
  git -C "$root/seed" add CHANGELOG.md
  git -C "$root/seed" commit -q -m 'main: update changelog'
  git -C "$root/seed" push -q "$root/remote/owner/repo.git" main
  MAIN_HEAD=$(git -C "$root/seed" rev-parse HEAD)

  git -C "$root/seed" checkout -q -b pr-clean "$MAIN_HEAD"
  printf 'fn main() { println!("ok"); }\n' >"$root/seed/main.rs"
  git -C "$root/seed" add main.rs
  git -C "$root/seed" commit -q -m 'pr: update main'
  git -C "$root/seed" push -q "$root/remote/owner/repo.git" pr-clean
  HEAD_CLEAN=$(git -C "$root/seed" rev-parse HEAD)

  cat >"$root/bin/maki" <<'EOF'
#!/usr/bin/env bash
printf 'called\n' >>"$MOCK_ROOT/maki.calls"
printf '{"summary":"Clean change.","verdict":"approve","findings":[]}\n' >"$PR_REVIEW_FINDINGS"
printf '{"type":"result","is_error":false,"result":"done"}\n'
EOF
  chmod +x "$root/bin/maki"

  cat >"$root/bin/bwrap" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  if [[ $1 == "--" ]]; then
    shift
    exec "$@"
  fi
  shift
done
exit 1
EOF
  chmod +x "$root/bin/bwrap"

  cat >"$root/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
method=GET
out=""
write_code=0
data_file=""
data_inline=""
url=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -sS|-fsS) shift ;;
    -K) cat >/dev/null; shift 2 ;;
    -m) shift 2 ;;
    -H) shift 2 ;;
    -X) method=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    --data) data_file=${2#@}; shift 2 ;;
    --data-binary) data_inline=$2; shift 2 ;;
    *) url=$1; shift ;;
  esac
done

send_body() {
  local body=$1 code=${2:-200}
  if [[ -n $out ]]; then
    printf '%s' "$body" >"$out"
  else
    printf '%s' "$body"
  fi
  if [[ $write_code -eq 1 ]]; then
    printf '%s' "$code"
  fi
}

if [[ $method == POST && $url == *"/hooks/pr-review" ]]; then
  printf '%s\n' "$data_inline" >>"$MOCK_ROOT/dispatched.jsonl"
  send_body '{}' 200
  exit 0
fi

if [[ $method == POST && $url == *"/reviews" ]]; then
  cp "$data_file" "$MOCK_ROOT/posted_review.json"
  printf 'review\n' >>"$MOCK_ROOT/posts.log"
  send_body '{"id":1}' 200
  exit 0
fi

if [[ $method == POST && $url == *"/issues/"*"/comments" ]]; then
  cp "$data_file" "$MOCK_ROOT/posted_comment.json"
  printf 'comment\n' >>"$MOCK_ROOT/posts.log"
  send_body '{"id":2}' 201
  exit 0
fi

case $url in
  *"/user")
    send_body '{"login":"reviewer-user"}'
    ;;
  *"/pulls?state=open"*)
    send_body "$(cat "$MOCK_ROOT/api/open_pulls.json")"
    ;;
  *"/pulls/"*"/reviews"*)
    num=$(printf '%s' "$url" | sed -E 's|.*/pulls/([0-9]+)/reviews.*|\1|')
    send_body "$(cat "$MOCK_ROOT/api/reviews_$num.json")"
    ;;
  *"/issues/"*"/comments"*)
    num=$(printf '%s' "$url" | sed -E 's|.*/issues/([0-9]+)/comments.*|\1|')
    if [[ -f "$MOCK_ROOT/api/comments_$num.json" ]]; then
      send_body "$(cat "$MOCK_ROOT/api/comments_$num.json")"
    else
      send_body '[]'
    fi
    ;;
  *"/pulls/"*)
    num=$(printf '%s' "$url" | sed -E 's|.*/pulls/([0-9]+)$|\1|')
    send_body "$(cat "$MOCK_ROOT/api/pull_$num.json")"
    ;;
  *)
    send_body '{}' 404
    ;;
esac
EOF
  chmod +x "$root/bin/curl"
}

run_review_case() {
  local root=$1 number=$2 head=$3 base=$4 author=$5
  MOCK_ROOT=$root \
  PATH="$root/bin:$PATH" \
  HOME="$root/home" \
  PR_REVIEW_DETACHED=1 \
  PR_REVIEW_STATE_DIR="$root/state" \
  RUNTIME_DIRECTORY="$root/runtime" \
  PR_REVIEW_REPOS="owner/repo" \
  PR_REVIEW_GITHUB_TOKEN="tok" \
  PR_REVIEW_LLM_ENV="$dir/prompt.md" \
  PR_REVIEW_PROMPT="$dir/prompt.md" \
  PR_REVIEW_MAX_TURNS=5 \
  PR_REVIEW_GIT_BASE_URL="file://$root/remote" \
  bash "$dir/review.sh" synchronize "$number" false "$head" "$base" "$author" User owner/repo
}

case1=$tmp/case1
setup_fixture "$case1"
jq -n --arg head "$HEAD_CONFLICT" --arg base "$MAIN_HEAD" \
  '{number:10, head:{sha:$head}, base:{ref:"main", sha:$base}, mergeable:false}' >"$case1/api/pull_10.json"
printf '[]' >"$case1/api/reviews_10.json"
run_review_case "$case1" 10 "$HEAD_CONFLICT" "$BASE0" int8-ptr >/dev/null 2>&1 || true

maki_count_1=0
[[ -f $case1/maki.calls ]] && maki_count_1=$(wc -l <"$case1/maki.calls" | tr -d ' ')
assert_eq "conflicting PR skips maki" "$maki_count_1" "0"
review_event_1=""
review_body_1=""
if [[ -f $case1/posted_review.json ]]; then
  review_event_1=$(jq -r '.event' "$case1/posted_review.json")
  review_body_1=$(jq -r '.body' "$case1/posted_review.json")
fi
assert_eq "conflicting PR posts REQUEST_CHANGES" "$review_event_1" "REQUEST_CHANGES"
assert_contains "conflict review names CHANGELOG.md in English" "$review_body_1" "CHANGELOG.md"
assert_contains "conflict review asks to resolve conflicts" "$review_body_1" "conflict"

comment_body_1=""
if [[ -f $case1/posted_comment.json ]]; then
  comment_body_1=$(jq -r '.body' "$case1/posted_comment.json")
fi
assert_contains "bot-authored conflicting PR pings @int8-ptr" "$comment_body_1" "@int8-ptr"

rm -f "$case1/posts.log" "$case1/posted_review.json" "$case1/posted_comment.json"
jq -n --arg sha "$HEAD_CONFLICT" \
  '[{user:{login:"reviewer-user"}, state:"CHANGES_REQUESTED", commit_id:$sha, body:"This pull request has merge conflicts with `main` in `CHANGELOG.md`."}]' >"$case1/api/reviews_10.json"
run_review_case "$case1" 10 "$HEAD_CONFLICT" "$BASE0" int8-ptr >/dev/null 2>&1 || true
posts_repeat=0
[[ -f $case1/posts.log ]] && posts_repeat=$(wc -l <"$case1/posts.log" | tr -d ' ')
assert_eq "already-flagged conflict is idempotent" "$posts_repeat" "0"

case2=$tmp/case2
setup_fixture "$case2"
jq -n --arg head "$HEAD_CONFLICT" --arg base "$MAIN_HEAD" \
  '{number:11, head:{sha:$head}, base:{ref:"main", sha:$base}, mergeable:false}' >"$case2/api/pull_11.json"
jq -n --arg sha "$HEAD_CONFLICT" \
  '[{user:{login:"reviewer-user"}, state:"APPROVED", commit_id:$sha, body:"Approved earlier."}]' >"$case2/api/reviews_11.json"
run_review_case "$case2" 11 "$HEAD_CONFLICT" "$MAIN_HEAD" human-dev >/dev/null 2>&1 || true
review_event_2=""
[[ -f $case2/posted_review.json ]] && review_event_2=$(jq -r '.event' "$case2/posted_review.json")
assert_eq "previously APPROVED PR that turns dirty gets REQUEST_CHANGES" "$review_event_2" "REQUEST_CHANGES"
human_comment_exists=0
[[ -f $case2/posted_comment.json ]] && human_comment_exists=1
assert_eq "human-authored PR does not get @int8-ptr ping comment" "$human_comment_exists" "0"

case3=$tmp/case3
setup_fixture "$case3"
jq -n --arg head "$HEAD_CLEAN" --arg base "$MAIN_HEAD" \
  '{number:12, head:{sha:$head}, base:{ref:"main", sha:$base}, mergeable:true}' >"$case3/api/pull_12.json"
printf '[]' >"$case3/api/reviews_12.json"
run_review_case "$case3" 12 "$HEAD_CLEAN" "$MAIN_HEAD" human-dev >/dev/null 2>&1 || true
maki_count_3=0
[[ -f $case3/maki.calls ]] && maki_count_3=$(wc -l <"$case3/maki.calls" | tr -d ' ')
assert_eq "clean PR runs maki" "$maki_count_3" "1"
review_event_3=""
[[ -f $case3/posted_review.json ]] && review_event_3=$(jq -r '.event' "$case3/posted_review.json")
assert_eq "clean PR posts APPROVE" "$review_event_3" "APPROVE"

case4=$tmp/case4
setup_fixture "$case4"
jq -n --arg h1 "$HEAD_CONFLICT" --arg h2 "$HEAD_CLEAN" --arg base "$MAIN_HEAD" '[
  {number:21, draft:false, head:{sha:$h1}, base:{sha:$base, ref:"main"}, user:{login:"int8-ptr", type:"User"}},
  {number:22, draft:false, head:{sha:$h1}, base:{sha:$base, ref:"main"}, user:{login:"int8-ptr", type:"User"}},
  {number:23, draft:false, head:{sha:$h2}, base:{sha:$base, ref:"main"}, user:{login:"int8-ptr", type:"User"}}
]' >"$case4/api/open_pulls.json"
jq -n --arg sha "$HEAD_CONFLICT" '[{user:{login:"reviewer-user"}, state:"APPROVED", commit_id:$sha}]' >"$case4/api/reviews_21.json"
jq -n --arg sha "$HEAD_CONFLICT" '[{user:{login:"reviewer-user"}, state:"CHANGES_REQUESTED", commit_id:$sha}]' >"$case4/api/reviews_22.json"
jq -n --arg sha "$HEAD_CLEAN" '[{user:{login:"reviewer-user"}, state:"APPROVED", commit_id:$sha}]' >"$case4/api/reviews_23.json"
jq -n '{mergeable:false}' >"$case4/api/pull_21.json"
jq -n '{mergeable:false}' >"$case4/api/pull_22.json"
jq -n '{mergeable:true}' >"$case4/api/pull_23.json"

MOCK_ROOT=$case4 \
PATH="$case4/bin:$PATH" \
PR_REVIEW_GITHUB_TOKEN="tok" \
PR_REVIEW_WEBHOOK_SECRET="sec" \
PR_REVIEW_PORT=6552 \
PR_REVIEW_STATE_DIR="$case4/state" \
RUNTIME_DIRECTORY="$case4/runtime" \
PR_REVIEW_REPOS="owner/repo" \
bash "$dir/sweep.sh" >/dev/null 2>&1 || true

dispatched_nums=""
[[ -f $case4/dispatched.jsonl ]] && dispatched_nums=$(jq -r '.number' "$case4/dispatched.jsonl" | paste -sd, -)
assert_eq "sweep dispatches only approved-but-now-conflicting PR" "$dispatched_nums" "21"

if grep -qi 'Russian' "$dir/prompt.md"; then
  fail=$((fail + 1))
  printf 'FAIL: prompt.md still mentions Russian\n' >&2
else
  pass=$((pass + 1))
fi
assert_contains "prompt.md requires English" "$(cat "$dir/prompt.md")" "English"

printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
