{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  inherit (lib) mkOption types;
  portableServiceLibrary = import "${pkgs.path}/lib/services/lib.nix" { inherit lib; };
  projectPackages = pkgs.callPackages ../pkgs { };
  treeContractLibrary = import ../lib/supervision-tree-contract.nix { inherit lib; };
  platformLibrary = import ../lib/platform.nix;
  cfg = config.supervision;

  defaultRuntimeRoot = platformLibrary.defaultUserRuntimeRoot pkgs.stdenv.hostPlatform;

  treeContract = treeContractLibrary.mkUser {
    name = cfg.tree.name;
    ownerName = config.home.username;
    ownerHome = config.home.homeDirectory;
    root = cfg.tree.runtimeRoot;
    inherit (cfg) stateDirectory;
  };

  modularServices = portableServiceLibrary.configure {
    serviceManagerPkgs = pkgs;
    extraRootModules = [
      (import ../lib/service-submodule.nix { runtimeNamePrefix = "user-"; })
    ];
    extraRootSpecialArgs = {
      s6Scope = "user";
      s6StateDirectory = cfg.stateDirectory;
      s6TreeOwner = treeContract.owner;
    };
  };

  declaredServices = if cfg.enable then cfg.services else { };
  renderedServices = import ../lib/render-services.nix {
    inherit lib pkgs treeContract;
    s6Package = projectPackages.s6;
    s6RcPackage = projectPackages.s6Rc;
    scope = "user";
    serviceDeclarations = declaredServices;
    producer = {
      kind = "home-manager";
      name = config.home.username;
    };
  };

  runtimeDirectoryAssignment = treeContractLibrary.runtimeDirectoryAssignment {
    contract = treeContract;
    inherit pkgs;
  };

  applyCurrent = pkgs.writeShellApplication {
    name = "nix-supervise-apply-current";
    runtimeInputs = [
      pkgs.coreutils
      projectPackages.applyProgram
    ];
    text = ''
      ${runtimeDirectoryAssignment}
      exec nix-supervise-apply \
        ${lib.escapeShellArg renderedServices.serviceBundle} \
        "$tree_runtime_directory" \
        ${lib.escapeShellArg cfg.stateDirectory}
    '';
  };
in
{
  options.supervision = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether Home Manager installs and applies this s6-rc service set.";
    };

    services = mkOption {
      type = types.attrsOf modularServices.serviceSubmodule;
      default = { };
      visible = "shallow";
      description = "Portable modular services rendered into this user's s6-rc database.";
    };

    stateDirectory = mkOption {
      type = types.str;
      default = "${config.home.homeDirectory}/.local/state/nix-supervise";
      description = "Persistent logs and generation-selected configuration links.";
    };

    applyOnActivation = mkOption {
      type = types.bool;
      default = true;
      description = "Apply the selected service bundle during Home Manager activation.";
    };

    tree = {
      name = mkOption {
        type = types.str;
        default = config.home.username;
        description = "Stable logical identity of this supervision tree.";
      };

      runtimeRoot = mkOption {
        type = types.str;
        default = defaultRuntimeRoot;
        description = "Host-provided root containing uid-named user supervision trees.";
      };
    };

    applyPackage = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "Generation-bound apply command used by activation and host boot adapters.";
    };
  };

  config = {
    assertions =
      lib.concatLists (
        lib.mapAttrsToList (
          name: service:
          portableServiceLibrary.getAssertions (options.supervision.services.loc ++ [ name ]) service
        ) cfg.services
      )
      ++ [
        {
          assertion = cfg.tree.runtimeRoot != "/" && lib.hasPrefix "/" cfg.tree.runtimeRoot;
          message = "supervision.tree.runtimeRoot must be a non-root absolute path";
        }
      ];

    warnings = lib.concatLists (
      lib.mapAttrsToList (
        name: service:
        portableServiceLibrary.getWarnings (options.supervision.services.loc ++ [ name ]) service
      ) cfg.services
    );

    supervision.applyPackage = applyCurrent;

    home.packages = lib.optionals cfg.enable [
      applyCurrent
      projectPackages.s6
      projectPackages.s6Rc
    ];

    home.activation.applySupervisedServices = lib.mkIf (cfg.enable && cfg.applyOnActivation) (
      lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        if [[ -n "''${DRY_RUN:-}" ]]; then
          echo "Would apply s6-rc service bundle ${renderedServices.serviceBundle}"
        else
          ${applyCurrent}/bin/nix-supervise-apply-current
        fi
      ''
    );
  };
}
