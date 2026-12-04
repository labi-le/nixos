{
  lib,
  pkgs,
  ...
}:

let
  scene = ./obs/files/scenes/FifineK420.json;
  profile = ./obs/files/profiles/FifineK420/basic.ini;

  seed = pkgs.writeShellScript "obs-seed-config" ''
    set -eu
    cfg="$HOME/.config/obs-studio"
    stamp="$cfg/.nix-seed-stamp"
    mkdir -p "$cfg/basic/scenes" "$cfg/basic/profiles/FifineK420"

    want="$(${pkgs.coreutils}/bin/sha256sum ${scene} ${profile} | ${pkgs.coreutils}/bin/cut -d' ' -f1 | ${pkgs.coreutils}/bin/paste -sd: -)"
    if [ "$(${pkgs.coreutils}/bin/cat "$stamp" 2>/dev/null || true)" != "$want" ]; then
      ${pkgs.coreutils}/bin/install -m 600 ${scene} "$cfg/basic/scenes/FifineK420.json"
      ${pkgs.coreutils}/bin/install -m 600 ${profile} "$cfg/basic/profiles/FifineK420/basic.ini"
      ${pkgs.coreutils}/bin/printf '%s' "$want" > "$stamp"
    fi
  '';
in
{
  programs.obs-studio = {
    enable = true;
    enableVirtualCamera = true;
    package = pkgs.symlinkJoin {
      name = "obs-studio-nix-seeded";
      paths = [ pkgs.obs-studio ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/obs --run ${lib.escapeShellArg seed}
      '';
    };
  };
}
