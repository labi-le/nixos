#!/usr/bin/env bash
set -u
export LC_ALL=C.UTF-8

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$dir/lib-naming.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/tmux"
chmod +x "$tmp/bin/tmux"
PATH="$tmp/bin:$PATH"

LIVE_NAME_HOST=pc
LIVE_NAME_MAX_LEN=20
naming_init

pass=0
fail=0

check() {
  local name=$1 got=$2 want=$3
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
    printf 'PASS %s\n' "$name"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$name" "$want" "$got"
  fi
}

branch_repo() {
  local path=$1 branch=$2
  git init -q "$path" >/dev/null 2>&1
  git -C "$path" symbolic-ref HEAD "refs/heads/$branch"
}

branch_repo "$tmp/nix" main
branch_repo "$tmp/work" feature-x

check 'agent domain keyword' \
  "$(label_for omp "$tmp/nix" 'π ⠋ Apply to hh.ru PHP Go remote jobs' 'omp')" \
  "$(printf '%s\t%s' hh hh)"

check 'agent noun keyword' \
  "$(label_for jcode "$tmp/nix" 'π ⠋ Fix parser' 'jcode')" \
  "$(printf '%s\t%s' parser parser)"

check 'agent acronym keyword' \
  "$(label_for omp "$tmp/nix" 'Добавь worktree и ADR' 'omp')" \
  "$(printf '%s\t%s' ADR ADR)"

check 'agent file keyword' \
  "$(label_for omp "$tmp/nix" 'Update agents.md rules' 'omp')" \
  "$(printf '%s\t%s' agents.md agents.md)"

check 'non-agent program uses title' \
  "$(label_for claude "$tmp/nix" 'refactor parser' 'claude')" \
  "$(printf '%s\t%s' 'refactor parser' 'refactor parser')"

check 'shell in main repo' \
  "$(label_for bash "$tmp/nix" 'pc' 'bash')" \
  "$(printf '%s\t%s' nix nix)"

check 'shell in feature branch' \
  "$(label_for bash "$tmp/work" 'pc' 'bash')" \
  "$(printf '%s\t%s' feature-x feature-x)"

check 'ssh with port and user' \
  "$(label_for ssh "$tmp/nix" 'pc' 'ssh -p 22 root@router')" \
  "$(printf '%s\t%s' ssh:router ssh:router)"

check 'mosh host' \
  "$(label_for mosh "$tmp/nix" 'pc' 'mosh router')" \
  "$(printf '%s\t%s' mosh:router mosh:router)"

check 'docker logs' \
  "$(label_for docker "$tmp/nix" 'pc' 'docker logs -f tg2llm-bot')" \
  "$(printf '%s\t%s' logs:tg2llm-bot logs:tg2llm-bot)"

check 'compose logs with service' \
  "$(label_for docker /srv/app 'pc' 'docker compose logs -f web')" \
  "$(printf '%s\t%s' dc:web dc:web)"

check 'compose logs without service' \
  "$(label_for docker /srv/app 'pc' 'docker compose logs -f')" \
  "$(printf '%s\t%s' dc:app dc:app)"

check 'program with host title falls to dir' \
  "$(label_for nvim "$tmp/nix" 'pc' 'nvim')" \
  "$(printf '%s\t%s' nix nix)"

check 'editor file title' \
  "$(label_for nvim "$tmp/nix" 'parser.rs - NVIM' 'nvim')" \
  "$(printf '%s\t%s' 'parser.rs - NVIM' 'parser.rs - NVIM')"

check 'shell prompt title ignored' \
  "$(label_for zsh "$tmp/nix" 'labile@pc:~/nix' 'zsh')" \
  "$(printf '%s\t%s' nix nix)"

mkdir -p "$tmp/bin2"
cat > "$tmp/bin2/tmux" <<'STUB'
#!/bin/sh
case "$*" in
  *list-windows*)
    printf '@1\tparser\n'
    printf '@2\tother\n'
    ;;
esac
exit 0
STUB
chmod +x "$tmp/bin2/tmux"
PATH="$tmp/bin2:$PATH"

check 'duplicate label gets suffix' "$(naming_unique_label @0 @9 parser)" 'parser2'
check 'free label stays' "$(naming_unique_label @0 @9 fresh)" 'fresh'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
