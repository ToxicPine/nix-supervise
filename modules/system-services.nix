# System-scope services for any module system. NixOS wraps this in
# nixos-services.nix; containers and other hosts evaluate it directly through
# lib.evalSystemServices. The containing module system must provide the
# `assertions` and `warnings` options, as NixOS and the standalone evaluator do.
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
  cfg = config.supervision.system;
  userRuntimeRoot = config.supervision.userRuntimeRoot;

  treeContract = treeContractLibrary.mkFixed {
    name = cfg.tree.name;
    ownerName = "root";
    ownerHome = "/var/empty";
    path = cfg.tree.runtimeDirectory;
    inherit (cfg) stateDirectory;
    inherit userRuntimeRoot;
  };

  modularServices = portableServiceLibrary.configure {
    serviceManagerPkgs = pkgs;
    extraRootModules = [
      (import ../lib/service-submodule.nix { runtimeNamePrefix = "system-"; })
    ];
    extraRootSpecialArgs = {
      s6Scope = "system";
      s6StateDirectory = cfg.stateDirectory;
      s6TreeOwner = treeContract.owner;
    };
  };

  declaredServices = if cfg.enable then cfg.services else { };
  renderedServices = import ../lib/render-services.nix {
    inherit lib pkgs treeContract;
    s6Package = projectPackages.s6;
    s6RcPackage = projectPackages.s6Rc;
    scope = "system";
    serviceDeclarations = declaredServices;
    producer = {
      kind = cfg.producer;
      name = cfg.tree.name;
    };
  };

  applyCurrent = pkgs.writeShellApplication {
    name = "nix-supervise-system-apply-current";
    runtimeInputs = [ projectPackages.applyProgram ];
    text = ''
      exec nix-supervise-apply \
        ${lib.escapeShellArg renderedServices.serviceBundle} \
        ${lib.escapeShellArg cfg.tree.runtimeDirectory} \
        ${lib.escapeShellArg cfg.stateDirectory}
    '';
  };
in
{
  imports = [ ./user-runtime-root.nix ];

  options.supervision.system = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether the host registers and applies the system s6-rc service set.";
    };

    services = mkOption {
      type = types.attrsOf modularServices.serviceSubmodule;
      default = { };
      visible = "shallow";
      description = "Portable modular services rendered into the system s6-rc database.";
    };

    stateDirectory = mkOption {
      type = types.str;
      default = "/var/lib/nix-supervise";
      description = "Persistent logs and generation-selected configuration links.";
    };

    producer = mkOption {
      type = types.str;
      default = "system";
      internal = true;
      description = "Host integration provenance recorded in the service manifest.";
    };

    tree = {
      name = mkOption {
        type = types.str;
        default = "system";
      };

      runtimeDirectory = mkOption {
        type = types.str;
        default = "/run/nix-supervise/system";
      };
    };

    treeContract = mkOption {
      type = types.attrs;
      readOnly = true;
      internal = true;
      description = "Fixed tree contract of the system tree, for host adapters.";
    };

    serviceBundle = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "Rendered service bundle with the compiled database and manifest.";
    };

    applyPackage = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "Generation-bound apply command that populates the running system tree.";
    };
  };

  config = {
    assertions =
      lib.concatLists (
        lib.mapAttrsToList (
          name: service:
          portableServiceLibrary.getAssertions (options.supervision.system.services.loc ++ [ name ]) service
        ) cfg.services
      )
      ++ [
        {
          assertion =
            cfg.tree.runtimeDirectory != userRuntimeRoot
            && !lib.hasPrefix "${userRuntimeRoot}/" cfg.tree.runtimeDirectory;
          message = "supervision.system.tree.runtimeDirectory must not overlap supervision.userRuntimeRoot";
        }
      ];

    warnings = lib.concatLists (
      lib.mapAttrsToList (
        name: service:
        portableServiceLibrary.getWarnings (options.supervision.system.services.loc ++ [ name ]) service
      ) cfg.services
    );

    supervision.system = {
      inherit treeContract;
      inherit (renderedServices) serviceBundle;
      applyPackage = applyCurrent;
    };
  };
}
