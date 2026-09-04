{
  config,
  lib,
  pkgs,
  ...
}:

let
  projectPackages = pkgs.callPackages ../pkgs { };
  hostAdapterLibrary = import ../lib/host-adapter.nix { inherit lib pkgs; };
  cfg = config.supervision.system;
in
{
  imports = [
    ./nixos-host-adapter.nix
    ./system-services.nix
  ];

  config = {
    supervision.system.producer = lib.mkDefault "nixos-system";

    environment.systemPackages = lib.optionals cfg.enable [
      cfg.applyPackage
      projectPackages.s6
      projectPackages.s6Rc
    ];

    services.nix-supervise.hostAdapter.trees = lib.mkIf cfg.enable {
      ${cfg.tree.name} = hostAdapterLibrary.treeFromContract {
        contract = cfg.treeContract;
        applyCommand = [ "/run/current-system/sw/bin/nix-supervise-system-apply-current" ];
        applyTriggers = [ cfg.serviceBundle ];
      };
    };
  };
}
