#!/usr/bin/env bash

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

tmux set-option -g automatic-rename on
tmux set-option -g automatic-rename-format '#{b:pane_current_path}'

tmux set-hook -g 'after-new-window[5410]' "run-shell -b '$CURRENT_DIR/name-window.sh --window #{window_id}'"
tmux set-hook -g 'after-select-window[5410]' "run-shell -b '$CURRENT_DIR/name-window.sh --window #{window_id}'"
tmux set-hook -g 'pane-focus-in[5410]' "run-shell -b '$CURRENT_DIR/name-window.sh --window #{window_id}'"
tmux set-hook -g 'client-session-changed[5410]' "run-shell -b '$CURRENT_DIR/name-window.sh --window #{window_id}'"
tmux set-option -g @resurrect-hook-post-restore-all "$CURRENT_DIR/name-window.sh --all"

key=$(tmux show-option -gqv @live_name_refresh_key 2>/dev/null)
[ -n "$key" ] || key=R
tmux bind-key "$key" run-shell -b "'$CURRENT_DIR/name-window.sh' --force --window #{window_id}"

tmux run-shell -b "'$CURRENT_DIR/watch-names.sh'"

"$CURRENT_DIR/name-window.sh" --all
