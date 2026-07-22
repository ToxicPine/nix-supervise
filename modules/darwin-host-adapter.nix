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

  accountState = pkgs.writeText "nix-supervise-darwin-account-state.json" (
    builtins.toJSON (
      lib.mapAttrs (_: user: {
        inherit (user) gid home uid;
      }) config.users.users
    )
  );

  makeTreeDaemon =
    treeName: tree:
    lib.nameValuePair "nix-supervise-tree-${treeName}" {
      command = lib.escapeShellArgs [
        "/run/current-system/sw/bin/nix-supervise-tree-run"
        tree.runtime.kind
        tree.owner
        tree.runtime.location
      ];
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Standard";
        ExitTimeOut = ((tree.shutdownTimeoutMs + 999) / 1000) + 10;
        AbandonProcessGroup = false;
        EnvironmentVariables = {
          NIX_SUPERVISE_SHUTDOWN_TIMEOUT_MS = toString tree.shutdownTimeoutMs;
          NIX_SUPERVISE_START_TIMEOUT_MS = toString tree.startTimeoutMs;
        };
      };
    };

  makeApplyDaemon =
    treeName: tree:
    let
      generationFingerprint = builtins.hashString "sha256" (
        toString accountState + "\n" + lib.concatStringsSep "\n" (map toString tree.applyTriggers)
      );
    in
    lib.nameValuePair "nix-supervise-apply-${treeName}" {
      command = toString (hostAdapterLibrary.makeApplyScript treeName tree);
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive.SuccessfulExit = false;
        ProcessType = "Standard";
        ThrottleInterval = 5;
        EnvironmentVariables = tree.applyEnvironment // {
          NIX_SUPERVISE_START_TIMEOUT_MS = toString tree.startTimeoutMs;
          # This value is intentionally consumed by launchd, not the apply
          # program: a changed plist reloads the generation-bound job.
          NIX_SUPERVISE_GENERATION_FINGERPRINT = generationFingerprint;
        };
      };
    };
in
{
  options.services.nix-supervise.hostAdapter = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Whether nix-darwin provides the declared outer s6 supervision trees.";
    };

    trees = mkOption {
      type = types.attrsOf hostAdapterLibrary.treeType;
      default = { };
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

    launchd.daemons =
      lib.mapAttrs' makeTreeDaemon cfg.trees
      // lib.mapAttrs' makeApplyDaemon (lib.filterAttrs (_: tree: tree.applyCommand != [ ]) cfg.trees);
  };
}
