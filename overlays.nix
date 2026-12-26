{ inputs, system }:

final: prev: {
  naberius = prev.callPackage ./pkgs/naberius.nix { src = inputs.naberius; };
  belphegor = inputs.belphegor.packages.${system}.default;
  deal = inputs.deal.packages.${system}.default;
  ayugram-desktop = inputs.ayugram-desktop.packages.${system}.default;

  swayfx-unwrapped = prev.swayfx-unwrapped.overrideAttrs (old: {
    mesonFlags = (old.mesonFlags or [ ]) ++ [ "-Dwerror=false" ];
  });

  niri = prev.niri.overrideAttrs (old: {
    cargoDeps = prev.runCommand "niri-vendor-smithay-unfocused-selection" { } ''
      cp -r ${old.cargoDeps} $out
      for dir in $out/source-git-0/smithay-[0-9]*; do
        chmod -R u+w "$dir"
        ${prev.patch}/bin/patch --batch -d "$dir" -p1 < ${./pkgs/smithay-2319-unfocused-selection.patch}
      done
    '';
  });

  nginxMainline = prev.nginxMainline.overrideAttrs (_: {
    version = "1.31.11";
    src = final.fetchurl {
      url = "https://nginx.org/download/nginx-1.31.11.tar.gz";
      hash = "sha256-cKlCPArbgsYJLOKu17ckwPtaUMoVdJsb429ddusZkV4=";
    };
  });

  grafana = prev.grafana.overrideAttrs (_: rec {
    version = "13.4.1";
    src = final.fetchFromGitHub {
      owner = "grafana";
      repo = "grafana";
      rev = "v${version}";
      hash = "sha256-bwd9UwflirlsMDSHE7EauL3AVqGA88TrW4xxOZC8FKE=";
    };
    pnpmDeps = final.buildPackages.fetchPnpmDeps {
      pname = "grafana";
      inherit version src;
      pnpm = final.pnpm_12;
      fetcherVersion = 4;
      hash = "sha256-0fj/ZJSZiwkwnWzEmYb963seqyyBbSERd/N2c0foJIk=";
    };
    vendorHash = "sha256-uRUvRxNArdcOJnhR+bVwetCZsy0RFY7qnGjW0iZi6JU=";
  });

  # xdpw asks PipeWire for two buffers while Chromium's capturer holds one, so
  # the stream wedges; sixteen buffers plus upstream #397 (issues #390/#395).
  xdg-desktop-portal-wlr = prev.xdg-desktop-portal-wlr.overrideAttrs (old: {
    version = "0.8.3-unstable-2026-07-09";
    src = final.fetchFromGitHub {
      owner = "emersion";
      repo = "xdg-desktop-portal-wlr";
      rev = "544e11481338a3784a11cb30561f06982fc0a158";
      hash = "sha256-qDL67snP2DFPp7Fgpru9MtC4iujWaz1A3c6ZALIoXnk=";
    };
    patches = (old.patches or [ ]) ++ [ ./pkgs/xdpw-pipewire-buffer-starvation.patch ];
    postPatch = (old.postPatch or "") + ''
      substituteInPlace include/pipewire_screencast.h \
        --replace-fail "#define XDPW_PWR_BUFFERS 2" "#define XDPW_PWR_BUFFERS 16"
    '';
  });

  equicord = (prev.equicord.override { pnpm_11 = final.pnpm_10; }).overrideAttrs (_: rec {
    version = "2026-11-07";
    src = final.fetchFromGitHub {
      owner = "Equicord";
      repo = "Equicord";
      rev = "200dba124066146a8f043fde7fc8b05e3dc5e68e";
      hash = "sha256-R31S8NVVYECxKBTGyyHUuf9Drc4q8pQALxKElwJxU1k=";
    };
    pnpmDeps = final.fetchPnpmDeps {
      pname = "equicord";
      inherit version src;
      pnpm = final.pnpm_10;
      fetcherVersion = 3;
      hash = "sha256-+W+itQv+BsB24B+wxKGAXfUikeJxqkDyVSZCXTsE8Ro=";
    };
    env = {
      EQUICORD_REMOTE = "Equicord/Equicord";
      EQUICORD_HASH = src.rev;
    };
  });

  equibop = prev.equibop.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/main/vencordDir.ts \
        --replace-fail 'join(SESSION_DATA_DIR, "equicord.asar")' '"${final.equicord}/equibop"'
    '';
  });

  getmyip = prev.callPackage ./pkgs/getmyip.nix { };
  ea-disable-overlay = prev.callPackage ./pkgs/ea-disable-overlay.nix { };
  generate-context = prev.callPackage ./pkgs/generate-context.nix { };
  tmux-session-switcher = prev.callPackage ./pkgs/tmux-session-switcher.nix { };
  openrgb-profile = prev.callPackage ./pkgs/openrgb-profile.nix { };
  openrgb-rescan = prev.callPackage ./pkgs/openrgb-rescan.nix { };
  keychron-backlight = prev.callPackage ./pkgs/keychron-backlight.nix { };
  keychron-litellm-status = prev.callPackage ./pkgs/keychron-litellm-status.nix {
    keychronBacklight = final.keychron-backlight;
  };
  clip-links = prev.callPackage ./pkgs/clip-links.nix { };
  yam = prev.callPackage ./pkgs/yam.nix { };
  cargo-slot = prev.callPackage ./pkgs/cargo-slot.nix { };
  mpv-prescalers = prev.callPackage ./pkgs/mpv-prescalers.nix { };
  snapcompact-render = prev.callPackage ./pkgs/snapcompact-render.nix { };
  lightshot-jumpscare = prev.callPackage ./pkgs/lightshot-jumpscare.nix { };
  agenix = inputs.agenix.packages.${system}.default;
  nur = (inputs.nur.overlays.default final prev).nur;
  apple-fonts = inputs.apple-fonts.packages.${system};
  nix-index-with-small-db = inputs.nix-index-database.packages.${system}.nix-index-with-small-db;
  index-repo = inputs.index-repo.packages.${system}.default;
  omp =
    let
      base = final.callPackage ./pkgs/omp-release.nix { };
    in
    prev.runCommand "omp-${base.version}" { nativeBuildInputs = [ prev.makeWrapper ]; } ''
      mkdir -p $out/bin
      makeWrapper ${base}/bin/omp $out/bin/omp \
        --set ONNXRUNTIME_NODE_INSTALL_CUDA skip \
        --set PI_SKIP_VERSION_CHECK 1
    '';
  maki = inputs.llm-agents.packages.${system}.maki;
  jcode = inputs.llm-agents.packages.${system}.jcode;
  mcp-nixos = inputs.mcp-nixos.packages.${system}.mcp-nixos;
  mcp-proxy = prev.callPackage ./pkgs/mcp-proxy.nix { };
  # langfuse still pins wrapt<2.0 while nixpkgs ships 2.2.2, so
  # pythonRuntimeDepsCheck fails and takes the whole litellm build (and with it
  # the system closure) down. That check asserts metadata, not actual
  # compatibility, and langfuse is only a transitive dep here -- nothing in
  # services.litellm enables langfuse tracing. nixos-unstable had the identical
  # failure as of 2026-07-26, so this cannot wait for an upstream bump. Relax
  # just the one bound; overrideScope keeps the rebuild to langfuse's dependents
  # instead of the whole python set.
  python3Packages = prev.python3Packages.overrideScope (
    _: pyPrev: {
      langfuse = pyPrev.langfuse.overridePythonAttrs (old: {
        pythonRelaxDeps = (old.pythonRelaxDeps or [ ]) ++ [ "wrapt" ];
      });
    }
  );
}
