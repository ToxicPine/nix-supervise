{
  lib,
  pkgs,
}:

let
  inherit (lib) mkOption types;
  platformLibrary = import ./platform.nix;
  treeContractLibrary = import ./supervision-tree-contract.nix { inherit lib; };
  defaultUserRuntimeRoot = platformLibrary.defaultUserRuntimeRoot pkgs.stdenv.hostPlatform;

  treeType = types.submodule (
    { name, ... }:
    {
      options = {
        owner = mkOption {
          type = types.str;
          default = name;
          description = "Unix account that owns the s6 supervision tree.";
        };

        runtime = {
          kind = mkOption {
            type = types.enum [
              "fixed"
              "user"
            ];
            default = "user";
            description = "Whether location is the exact tree path or a uid-parent runtime root.";
          };

          location = mkOption {
            type = types.str;
            default = defaultUserRuntimeRoot;
            description = "Fixed runtime directory or parent of uid-named user tree directories.";
          };
        };

        applyCommand = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Generation-stable command used to populate the ready tree at boot.";
        };

        applyEnvironment = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Explicit environment supplied to the generation-owned apply command.";
        };

        applyTriggers = mkOption {
          type = types.listOf types.path;
          default = [ ];
          description = "Store paths whose changes require this tree's selected-generation apply command to run again.";
        };

        shutdownTimeoutMs = mkOption {
          type = types.ints.positive;
          default = 30000;
        };

        startTimeoutMs = mkOption {
          type = types.ints.positive;
          default = 30000;
        };
      };
    }
  );

  runtimeDirectoryAssignment =
    tree:
    treeContractLibrary.runtimeDirectoryAssignmentFor {
      inherit pkgs;
      inherit (tree.runtime) kind location;
      ownerName = tree.owner;
    };

  treeRuntimeKey =
    tree:
    if tree.runtime.kind == "fixed" then
      "fixed:${tree.runtime.location}"
    else
      "user:${tree.runtime.location}:${tree.owner}";
in
{
  inherit treeRuntimeKey treeType;

  treesHaveUniqueRuntimeDirectories =
    trees:
    let
      runtimeKeys = map treeRuntimeKey (lib.attrValues trees);
    in
    builtins.length runtimeKeys == builtins.length (lib.unique runtimeKeys);

  makeApplyScript =
    treeName: tree:
    pkgs.writeShellScript "nix-supervise-host-apply-${treeName}" ''
      set -euo pipefail
      ${runtimeDirectoryAssignment tree}
      exec /run/current-system/sw/bin/nix-supervise-tree-apply-as \
        ${lib.escapeShellArg tree.owner} \
        "$tree_runtime_directory" \
        ${lib.escapeShellArgs tree.applyCommand}
    '';

  # Render a host tree as services of a parent s6-rc tree: a longrun for the
  # runner, ready when the scan answers, and a oneshot that runs the
  # generation-bound apply command once the tree is ready. This is the s6
  # counterpart of the systemd and launchd adapters, for hosts whose init is
  # itself an s6 tree, such as containers.
  renderS6Services =
    {
      treeName,
      tree,
      treeRunner,
      treeDependencies ? { },
      applyDependencies ? { },
      applyTimeoutMs ? 0,
    }:
    let
      # Apply the same defaults as the systemd/launchd adapters, including
      # descriptions returned directly by treeFromContract.
      treeConfig =
        (lib.evalModules {
          modules = [
            {
              options.trees = mkOption { type = types.attrsOf treeType; };
              config.trees.${treeName} = tree;
            }
          ];
        }).config.trees.${treeName};
      treeService = "tree-${treeName}";
      applyService = "apply-${treeName}";
      environmentArguments =
        environment: lib.mapAttrsToList (name: value: "${name}=${value}") environment;
      applyScript =
        (pkgs.writeShellScript "nix-supervise-s6-apply-${treeName}" ''
          set -euo pipefail
          ${runtimeDirectoryAssignment treeConfig}
          exec ${treeRunner}/bin/nix-supervise-tree-apply-as \
            ${lib.escapeShellArg treeConfig.owner} \
            "$tree_runtime_directory" \
            ${lib.escapeShellArgs treeConfig.applyCommand}
        '').overrideAttrs
          {
            # Triggers need not occur in applyCommand (which may use a stable
            # profile path). Include them in the derivation identity
            # so a changed trigger changes the apply service's definition.
            inherit (treeConfig) applyTriggers;
          };
    in
    {
      inherit applyService treeService;

      services = {
        ${treeService} = {
          process.argv = [
            "${pkgs.coreutils}/bin/env"
            "NIX_SUPERVISE_SHUTDOWN_TIMEOUT_MS=${toString treeConfig.shutdownTimeoutMs}"
            "NIX_SUPERVISE_START_TIMEOUT_MS=${toString treeConfig.startTimeoutMs}"
            "${treeRunner}/bin/nix-supervise-tree-run"
            "-n"
            "3"
            treeConfig.runtime.kind
            treeConfig.owner
            treeConfig.runtime.location
          ];
          s6 = {
            notificationFd = 3;
            restartOnChange = true;
            dependencies = treeDependencies;
            timeoutUp = treeConfig.startTimeoutMs + 10000;
            # The runner performs its own ordered shutdown inside its window;
            # escalate only after that has clearly failed.
            timeoutDown = treeConfig.shutdownTimeoutMs + 20000;
            timeoutKill = treeConfig.shutdownTimeoutMs + 10000;
            # The scan is a child of the shell runner. Escalating against the
            # shell alone would leave a stuck scan holding its directory lock.
            killProcessGroup = true;
          };
        };

        ${applyService} = {
          process.argv = [
            "${pkgs.coreutils}/bin/env"
            "NIX_SUPERVISE_START_TIMEOUT_MS=${toString treeConfig.startTimeoutMs}"
          ]
          ++ environmentArguments treeConfig.applyEnvironment
          ++ [ (toString applyScript) ];
          s6 = {
            type = "oneshot";
            restartOnChange = true;
            timeoutUp = applyTimeoutMs;
            dependencies = applyDependencies // {
              ${treeService} = { };
            };
          };
        };
      };
    };

  treeFromContract =
    {
      contract,
      applyCommand,
      applyEnvironment ? { },
      applyTriggers ? [ ],
    }:
    {
      owner = contract.owner.name;
      runtime =
        if contract.runtime.kind == "fixed" then
          {
            kind = "fixed";
            location = contract.runtime.path;
          }
        else
          {
            kind = "user";
            location = contract.runtime.root;
          };
      inherit applyCommand applyEnvironment applyTriggers;
    };
}
