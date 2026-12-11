#!/usr/bin/env bash
set -u
export LC_ALL=C.UTF-8

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$DIR/lib-naming.sh"

naming_init
LIVE_NAME_HOST=$(tmux display -p '#{host}' 2>/dev/null)
interval=$(naming_option @live_name_watch_interval 2)

server=$(tmux display -p '#{pid}' 2>/dev/null) || exit 0
pidfile="${TMPDIR:-/tmp}/tmux-live-names-${UID:-0}-${server}.pid"
self="$DIR/watch-names.sh"

if [ -f "$pidfile" ]; then
  read -r old_pid old_self < "$pidfile" || true
  if [ -n "${old_pid:-}" ] && kill -0 "$old_pid" 2>/dev/null; then
    if [ "${old_self:-}" = "$self" ]; then
      exit 0
    fi
    old_args=$(ps -o args= -p "$old_pid" 2>/dev/null) || old_args=""
    case $old_args in
      *watch-names.sh*)
        kill "$old_pid" 2>/dev/null
        sleep 0.3
        ;;
    esac
  fi
fi
printf '%s %s\n' "$$" "$self" > "$pidfile"
cleanup() {
  local owner=""
  if [ -f "$pidfile" ]; then
    read -r owner _ < "$pidfile" || true
  fi
  if [ "${owner:-}" = "$$" ]; then
    rm -f "$pidfile"
  fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM

while :; do
  listing=$(tmux list-windows -a -F '#{session_id}	#{window_id}	#{pane_current_command}	#{pane_current_path}	#{pane_title}	#{window_name}	#{automatic-rename}	#{pane_pid}' 2>/dev/null) || break
  while IFS=$'\t' read -r sess id cmd path title name auto pid; do
    [ "$auto" = 1 ] || continue
    args=""
    case $cmd in
      ssh|mosh|docker|podman|docker-compose)
        args=$(naming_proc_args "${pid:-}")
        ;;
    esac
    spec=$(label_for "$cmd" "$path" "$title" "${args:-}") || continue
    want=${spec#*$'\t'}
    [ -n "$want" ] || continue
    want=$(naming_unique_label "$sess" "$id" "$want")
    fmt=$want
    if [ "$name" != "$want" ]; then
      tmux set-option -w -t "$id" automatic-rename-format "$fmt" 2>/dev/null
      tmux rename-window -t "$id" "$want" 2>/dev/null
      tmux set-option -w -t "$id" automatic-rename on 2>/dev/null
    fi
  done <<< "$listing"
  sleep "$interval"
done
