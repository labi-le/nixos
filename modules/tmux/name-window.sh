#!/usr/bin/env bash
set -u
export LC_ALL=C.UTF-8

opt() {
  local value
  value=$(tmux show-option -gqv "$1" 2>/dev/null)
  printf '%s' "${value:-$2}"
}

max_len=$(opt @live_name_max_len 20)
agent_re=$(opt @live_name_agent_re '^(omp|claude|codex|opencode|gemini|aider|crush|goose|node|bun|[0-9]+\.[0-9]+(\.[0-9]+)?)$')
shell_re=$(opt @live_name_shell_re '^(bash|zsh|fish|sh|nu|dash|ksh|tcsh|pwsh)$')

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

shorten() {
  if [ "${#1}" -gt "$max_len" ]; then
    printf '%s…' "${1:0:$max_len}"
  else
    printf '%s' "$1"
  fi
}

describe() {
  local window=$1 meta cmd path title in_mode label branch
  meta=$(tmux display -p -t "$window" '#{pane_current_command}	#{pane_current_path}	#{pane_title}	#{pane_in_mode}' 2>/dev/null) || return 1
  IFS=$'\t' read -r cmd path title in_mode <<< "$meta"
  if [ "${in_mode:-0}" = 1 ]; then
    return 1
  fi
  if [[ $cmd =~ $agent_re ]] && [ -n "$title" ] && [ "$title" != "$host" ]; then
    printf '#{=/%s/…:pane_title}\t%s\n' "$max_len" "$(shorten "$title")"
    return 0
  fi
  if [[ $cmd =~ $shell_re ]]; then
    label=$(basename "$path")
  elif command -v git >/dev/null 2>&1 && branch=$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null); then
    if [ "$branch" = main ] || [ "$branch" = master ]; then
      label=$(basename "$(git -C "$path" rev-parse --show-toplevel 2>/dev/null)")
    else
      label=$branch
    fi
  else
    label="$cmd:$(basename "$path")"
  fi
  if [ -z "$label" ]; then
    label=$cmd
  fi
  printf '%s\t%s\n' "$label" "$(shorten "$label")"
}

apply() {
  local window=$1 spec fmt name current auto
  spec=$(describe "$window") || return 0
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

host=$(tmux display -p '#{host}' 2>/dev/null)

if [ "$everything" = 1 ] || [ -z "$target" ]; then
  while IFS= read -r window; do
    apply "$window"
  done < <(tmux list-windows -a -F '#{window_id}' 2>/dev/null)
else
  apply "$target"
fi
