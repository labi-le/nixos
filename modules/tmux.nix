{ pkgs, ... }:

{
  programs.tmux = {
    enable = true;
    shortcut = "a";
    baseIndex = 1;
    escapeTime = 10;

    plugins = with pkgs.tmuxPlugins; [
      resurrect
      continuum
    ];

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

      set -g mouse on
      set-option -g window-size latest

      bind x if-shell -F '#{pane_floating_flag}' 'kill-pane' 'kill-window'
      bind X kill-pane

      bind r command-prompt -I "#W" { rename-window "%%" }

      set -s extended-keys on
      set -as terminal-features '*:extkeys'
      set -s extended-keys-format csi-u

      set -g allow-passthrough on
    '';
  };
}
