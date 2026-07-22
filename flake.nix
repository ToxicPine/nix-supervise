{
  description = "Portable s6/s6-rc supervision modules for Home Manager, NixOS, and nix-darwin";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    microvm = {
      url = "github:microvm-nix/microvm.nix/main";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,

      home-manager,
      microvm,
      nix-darwin,
    }:
    let
      inherit (nixpkgs) lib;
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = lib.genAttrs supportedSystems;
      pkgsFor = system: import nixpkgs { inherit system; };

      runtime = import ./default.nix { inherit nixpkgs; };
    in
    runtime
    // {
      checks = forAllSystems (
        system:
        import ./tests {
          inherit
            home-manager
            microvm
            nix-darwin
            nixpkgs
            ;
          inherit
            self
            system
            ;
          pkgs = pkgsFor system;
        }
      );

      formatter = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        pkgs.writeShellApplication {
          name = "nix-supervise-format";
          runtimeInputs = [
            pkgs.findutils
            pkgs.nixfmt
          ];
          text = ''
            if (( $# > 0 )); then
              exec nixfmt "$@"
            fi
            find . -type f -name '*.nix' -not -path './.git/*' -print0 \
              | xargs -0 --no-run-if-empty nixfmt
          '';
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.cargo
              pkgs.clippy
              pkgs.nixfmt
              pkgs.pkg-config
              pkgs.ripgrep
              pkgs.rustc
              pkgs.rustfmt
            ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.acl ];
          };
        }
      );
    };
}
