#!/usr/bin/env bash
set -u
export LC_ALL=C.UTF-8

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$dir/lib-naming.sh"

LIVE_NAME_HOST=$(tmux display -p '#{host}' 2>/dev/null)
naming_init

force=0
everything=0
target=""
while [ $# -gt 0 ]; do
  case "$1" in
    --force) force=1 ;;
    --window) shift; target=${1:-} ;;
    --all) everything=1 ;;
  esac
  shift
done

foreground_args() {
  local pid=$1 tpgid line=""
  [ -n "$pid" ] || return 0
  tpgid=$(ps -o tpgid= -p "$pid" 2>/dev/null)
  tpgid=${tpgid//[[:space:]]/}
  [ -n "$tpgid" ] || return 0
  [ -r "/proc/$tpgid/cmdline" ] || return 0
  line=$(tr '\0' ' ' < "/proc/$tpgid/cmdline" 2>/dev/null)
  printf '%s' "${line% }"
}

spec_for() {
  local window=$1 meta cmd path title in_mode pid
  meta=$(tmux display -p -t "$window" '#{pane_current_command}	#{pane_current_path}	#{pane_title}	#{pane_in_mode}	#{pane_pid}' 2>/dev/null) || return 1
  IFS=$'\t' read -r cmd path title in_mode pid <<< "$meta"
  [ "${in_mode:-0}" = 1 ] && return 1
  label_for "$cmd" "$path" "$title" "$(foreground_args "${pid:-}")"
}

apply() {
  local window=$1 spec fmt name current auto
  spec=$(spec_for "$window") || return 0
  fmt=${spec%%$'\t'*}
  name=${spec#*$'\t'}
  current=$(tmux display -p -t "$window" '#{window_name}' 2>/dev/null)
  auto=$(tmux display -p -t "$window" '#{automatic-rename}' 2>/dev/null)
  if [ "$auto" = 0 ] && [ "$force" = 0 ]; then
    return 0
  fi
  if [ "$current" = "$name" ] && [ "$auto" = 1 ]; then
    return 0
  fi
  tmux set-option -w -t "$window" automatic-rename-format "$fmt"
  tmux rename-window -t "$window" "$name"
  tmux set-option -w -t "$window" automatic-rename on
}

if [ "$everything" = 1 ] || [ -z "$target" ]; then
  while IFS= read -r window; do
    apply "$window"
  done < <(tmux list-windows -a -F '#{window_id}' 2>/dev/null)
else
  apply "$target"
fi
