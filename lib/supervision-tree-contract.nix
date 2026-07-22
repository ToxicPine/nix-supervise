{ lib }:

let
  inherit (lib) escapeShellArg;
  isNonRootAbsolutePath = path: path != "/" && lib.hasPrefix "/" path;

  validate =
    contract:
    assert lib.assertMsg (contract.name != "") "tree name must not be empty";
    assert lib.assertMsg (
      contract.owner.name != ""
    ) "tree ${contract.name} owner name must not be empty";
    assert lib.assertMsg (isNonRootAbsolutePath contract.owner.home)
      "tree ${contract.name} owner home must be a non-root absolute path";
    assert lib.assertMsg (isNonRootAbsolutePath contract.stateDirectory)
      "tree ${contract.name} state directory must be a non-root absolute path";
    assert lib.assertMsg (
      contract.runtime.kind == "fixed" || contract.runtime.kind == "user"
    ) "tree ${contract.name} runtime kind must be fixed or user";
    assert lib.assertMsg (
      contract.runtime.kind != "fixed" || isNonRootAbsolutePath contract.runtime.path
    ) "fixed tree ${contract.name} runtime path must be a non-root absolute path";
    assert lib.assertMsg (
      contract.runtime.kind != "user" || isNonRootAbsolutePath contract.runtime.root
    ) "user tree ${contract.name} runtime root must be a non-root absolute path";
    contract;

  # Shared shell fragment resolving a tree's runtime directory into
  # $tree_runtime_directory. Generated scripts use it instead of duplicating
  # resolution logic.
  runtimeDirectoryAssignmentFor =
    {
      kind,
      location,
      ownerName,
      pkgs,
    }:
    if kind == "fixed" then
      "tree_runtime_directory=${escapeShellArg location}"
    else
      ''
        tree_owner_uid="$(${pkgs.coreutils}/bin/id -u -- ${escapeShellArg ownerName})"
        tree_runtime_directory=${escapeShellArg location}/$tree_owner_uid
      '';
in
{
  mkFixed =
    {
      name,
      ownerName,
      ownerHome,
      path,
      stateDirectory,
      userRuntimeRoot,
    }:
    validate {
      inherit name stateDirectory userRuntimeRoot;
      owner = {
        name = ownerName;
        home = ownerHome;
      };
      runtime = {
        kind = "fixed";
        inherit path;
      };
    };

  mkUser =
    {
      name,
      ownerName,
      ownerHome,
      root,
      stateDirectory,
    }:
    validate {
      inherit name stateDirectory;
      userRuntimeRoot = root;
      owner = {
        name = ownerName;
        home = ownerHome;
      };
      runtime = {
        kind = "user";
        inherit root;
      };
    };

  inherit runtimeDirectoryAssignmentFor;

  runtimeDirectoryAssignment =
    { contract, pkgs }:
    runtimeDirectoryAssignmentFor {
      inherit pkgs;
      inherit (contract.runtime) kind;
      ownerName = contract.owner.name;
      location =
        if contract.runtime.kind == "fixed" then contract.runtime.path else contract.runtime.root;
    };
}
