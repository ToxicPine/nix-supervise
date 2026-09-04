let
  sources = import ./npins;
in
{
  nixpkgs ? sources.nixpkgs,
}:

let
  nixpkgsPath = nixpkgs.outPath;
  lib = import (nixpkgsPath + "/lib");

  supportedSystems = [
    "x86_64-linux"
    "aarch64-linux"
    "aarch64-darwin"
  ];
  forAllSystems = lib.genAttrs supportedSystems;
  pkgsFor = system: import nixpkgsPath { inherit system; };

  self = {
    lib = import ./lib { inherit lib; };

    homeManagerModules.default = import ./modules/home-manager.nix;

    # Portable modules for module systems other than NixOS, nix-darwin, and
    # Home Manager; see lib.evalSystemServices for a standalone evaluator.
    modules.systemServices = import ./modules/system-services.nix;

    nixosModules = {
      hostAdapter = import ./modules/nixos-host-adapter.nix;
      homeManagerServices = import ./modules/nixos-home-manager-services.nix;
      userServices = import ./modules/nixos-user-services.nix;
      systemServices = import ./modules/nixos-services.nix;
      default = {
        imports = [
          self.nixosModules.systemServices
          self.nixosModules.userServices
        ];
      };
    };

    darwinModules = {
      hostAdapter = import ./modules/darwin-host-adapter.nix;
      homeManagerServices = import ./modules/darwin-home-manager-services.nix;
      userServices = import ./modules/darwin-user-services.nix;
      default = self.darwinModules.userServices;
    };

    packages = forAllSystems (
      system:
      let
        pkgs = pkgsFor system;
        projectPackages = pkgs.callPackages ./pkgs { };
      in
      projectPackages
      // {
        default = projectPackages.runtimeTools;
      }
    );

  };
in
self
