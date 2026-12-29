{ ... }:

{
  programs.zellij = {
    enable = true;
    extraConfig = ''
      serialize_pane_viewport true
      pane_frames false
      show_startup_tips false
      default_layout "compact"

      keybinds {
          normal {
              bind "Ctrl a" { GoToNextTab; }
              bind "Ctrl n" { NewTab; }
              bind "Ctrl d" { Detach; }
              bind "Ctrl x" { CloseFocus; }
          }
      }
    '';
  };
}
