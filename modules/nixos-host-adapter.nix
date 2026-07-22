{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib) mkIf mkOption types;
  cfg = config.services.nix-supervise.hostAdapter;
  projectPackages = pkgs.callPackages ../pkgs { };
  hostAdapterLibrary = import ../lib/host-adapter.nix { inherit lib pkgs; };

  accountState = pkgs.writeText "nix-supervise-account-state.json" (
    builtins.toJSON (
      lib.mapAttrs (_: user: {
        inherit (user) group home uid;
      }) config.users.users
    )
  );

  makeTreeUnit =
    treeName: tree:
    lib.nameValuePair "nix-supervise-tree-${treeName}" {
      description = "nix-supervise outer s6 tree ${treeName}";
      wantedBy = [ "multi-user.target" ];
      after = [
        "local-fs.target"
        "systemd-tmpfiles-setup.service"
      ];
      serviceConfig = {
        Type = "simple";
        ExecStart = lib.escapeShellArgs [
          "/run/current-system/sw/bin/nix-supervise-tree-run"
          tree.runtime.kind
          tree.owner
          tree.runtime.location
        ];
        Restart = "always";
        RestartSec = 1;
        KillMode = "mixed";
        TimeoutStopSec = "${toString (((tree.shutdownTimeoutMs + 999) / 1000) + 10)}s";
      };
      environment = {
        NIX_SUPERVISE_SHUTDOWN_TIMEOUT_MS = toString tree.shutdownTimeoutMs;
        NIX_SUPERVISE_START_TIMEOUT_MS = toString tree.startTimeoutMs;
      };
    };

  makeApplyUnit =
    treeName: tree:
    lib.nameValuePair "nix-supervise-apply-${treeName}" {
      description = "Apply selected Nix generation to nix-supervise tree ${treeName}";
      wantedBy = [ "multi-user.target" ];
      requires = [ "nix-supervise-tree-${treeName}.service" ];
      wants = [ "nix-daemon.socket" ];
      after = [
        "nix-daemon.socket"
        "nix-supervise-tree-${treeName}.service"
        "systemd-tmpfiles-setup.service"
      ];
      restartTriggers = [ accountState ] ++ tree.applyTriggers;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = hostAdapterLibrary.makeApplyScript treeName tree;
      };
      environment = tree.applyEnvironment // {
        NIX_SUPERVISE_START_TIMEOUT_MS = toString tree.startTimeoutMs;
      };
    };
in
{
  options.services.nix-supervise.hostAdapter = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether NixOS provides the declared outer s6 supervision trees.";
    };

    trees = mkOption {
      type = types.attrsOf hostAdapterLibrary.treeType;
      default = { };
      description = "Outer s6 trees booted by systemd without translating their child services.";
    };
  };

  config = mkIf cfg.enable {
    assertions =
      lib.mapAttrsToList (treeName: tree: {
        assertion = tree.runtime.location != "/" && lib.hasPrefix "/" tree.runtime.location;
        message = "nix-supervise host tree ${treeName} requires a non-root absolute runtime location";
      }) cfg.trees
      ++ [
        {
          assertion = hostAdapterLibrary.treesHaveUniqueRuntimeDirectories cfg.trees;
          message = "nix-supervise host trees must use distinct runtime directories";
        }
      ];

    environment.systemPackages = [ projectPackages.treeRunner ];

    systemd.services =
      lib.mapAttrs' makeTreeUnit cfg.trees
      // lib.mapAttrs' makeApplyUnit (lib.filterAttrs (_: tree: tree.applyCommand != [ ]) cfg.trees);
  };
}
