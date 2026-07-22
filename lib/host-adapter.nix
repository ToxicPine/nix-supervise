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
