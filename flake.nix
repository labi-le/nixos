{
  description = "My system configuration";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixvim.url = "github:nix-community/nixvim";
    belphegor.url = "github:labi-le/belphegor";
    andromalius = {
      url = "github:labi-le/andromalius";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    wl-uploader.url = "github:labi-le/wl-paste-uploader";
    deal.url = "github:labi-le/deal";
    chaotic.url = "github:chaotic-cx/nyx/nyxpkgs-unstable";
    ayugram-desktop.url = "github:ndfined-crp/ayugram-desktop";
    musnix.url = "github:musnix/musnix";

    ide.url = "path:./modules/ide";
    agenix.url = "github:ryantm/agenix";

    # accela.url = "github:labi-le/enter-the-wired";

    ngate-wrapped.url = "git+ssh://git@github.com/labi-le/ngate-wrapped?dir=qcow2";
    index-repo.url = "git+ssh://git@github.com/labi-le/index-repo";
    sub-preprocessor.url = "git+ssh://git@github.com/labi-le/sub-preprocessor";
    tidal-syncer.url = "git+ssh://git@github.com/labi-le/tidal-syncer";
    naberius = {
      url = "git+ssh://git@github.com/labi-le/naberius?rev=0851d8e1dd1b3cf0fe4fb7435444ac2105474706";
      flake = false;
    };
    nur = {
      url = "github:nix-community/NUR";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    apple-fonts.url = "github:Lyndeno/apple-fonts.nix";
    stylix.url = "github:danth/stylix";
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    omp = {
      url = "github:can1357/oh-my-pi";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents.url = "github:numtide/llm-agents.nix";
    mcp-nixos = {
      url = "github:utensils/mcp-nixos/v3.2.2";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs:
    let
      system = "x86_64-linux";

      overlays = [
        (import ./overlays.nix { inherit inputs system; })
        inputs.tidal-syncer.overlays.default
      ];

      pkgs = import inputs.nixpkgs {
        inherit system overlays;
        config.allowUnfree = true;
      };

      commonModules = [
        ./settings.nix
        ./modules/host-traits.nix
        ./modules/sccache.nix
        inputs.stylix.nixosModules.stylix
        inputs.nixvim.nixosModules.nixvim
        inputs.chaotic.nixosModules.default
        inputs.musnix.nixosModules.musnix
        inputs.ide.nixosModules.default
        inputs.agenix.nixosModules.default
        inputs.ngate-wrapped.nixosModules.default
        inputs.nur.modules.nixos.default
        inputs.belphegor.nixosModules.default
        inputs.wl-uploader.nixosModules.default
        inputs.omp.nixosModules.default
        ./modules/shell/registry.nix
      ];

      baseConfig = {
        nixpkgs.overlays = overlays;
        nixpkgs.config.allowUnfree = true;
      };

      homeManagerConfig = {
        home-manager = {
          useUserPackages = true;
          useGlobalPkgs = true;
          backupFileExtension = "hm-backup";
        };
      };

      mkSystem =
        hostname: configFile: withHomeManager:
        inputs.nixpkgs.lib.nixosSystem {
          specialArgs = { inherit inputs; };
          modules = [
            configFile
            ./hosts/hardware-${hostname}.nix
            { networking.hostName = hostname; }
            baseConfig
          ]
          ++ commonModules
          ++ inputs.nixpkgs.lib.optionals withHomeManager [
            inputs.home-manager.nixosModules.home-manager
            homeManagerConfig
          ];
        };

    in
    {
      nixosConfigurations = {
        pc = mkSystem "pc" ./hosts/configuration.nix true;
        fx516 = mkSystem "fx516" ./hosts/configuration-fx516.nix true;
        notebook = mkSystem "notebook" ./hosts/configuration-notebook.nix true;
        server = mkSystem "server" ./hosts/configuration-server.nix false;
      };

      devShells.${system} = import ./modules/shell/devshells.nix {
        inherit pkgs inputs system;
      };
    };
}
