{ pkgs, ... }:

{
  programs.tmux = {
    enable = true;
    shortcut = "a";
    baseIndex = 1; # start window & pane numbering at 1 (0 is awkward to reach)
    escapeTime = 10; # NixOS default is 500ms, which makes Esc/double-Esc sluggish

    plugins = with pkgs.tmuxPlugins; [
      resurrect
      continuum
    ];

    # Plugin @options must precede the plugins' run-shell lines.
    extraConfigBeforePlugins = ''
      set -g @continuum-restore 'on'
      set -g @continuum-save-interval '10'
      set -g @resurrect-processes 'false'
      set -g @resurrect-capture-pane-contents 'on'
      set -g exit-empty off
    '';

    extraConfig = ''
      set -g @live_name_max_len '32'
      set -g @live_name_watch_interval '2'
      run-shell ${./tmux}/live-names.tmux

      # enable mouse support: scroll, click to select pane/window, drag to resize
      set -g mouse on
      set-option -g window-size latest

      # close current window with prefix + x
      bind x kill-window

      bind r command-prompt -I "#W" { rename-window "%%" }

      # Forward the kitty keyboard protocol (CSI-u) to apps running inside tmux.
      # Lets TUIs distinguish Shift+Enter from Enter (-> newline) and receive
      # unambiguous Esc events (-> reliable double-Esc). Needs a CSI u
      # terminal + tmux >= 3.5 for extended-keys-format.
      set -s extended-keys on
      set -as terminal-features '*:extkeys'
      set -s extended-keys-format csi-u

      set -g allow-passthrough on
    '';
  };
}
