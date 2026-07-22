{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  inherit (lib) mkOption types;
  cfg = config.supervision;
  projectPackages = pkgs.callPackages ../pkgs { };
  portableServiceLibrary = import "${pkgs.path}/lib/services/lib.nix" { inherit lib; };
  treeContractLibrary = import ../lib/supervision-tree-contract.nix { inherit lib; };
  hostAdapterLibrary = import ../lib/host-adapter.nix { inherit lib pkgs; };
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  hostUsers = config.users.users;

  userTreeType = types.submodule (
    { config, name, ... }:
    let
      treeOwner = {
        home = config.homeDirectory;
        name = config.owner;
      };
      modularServices = portableServiceLibrary.configure {
        serviceManagerPkgs = pkgs;
        extraRootModules = [
          (import ../lib/service-submodule.nix { runtimeNamePrefix = "user-"; })
        ];
        extraRootSpecialArgs = {
          s6Scope = "user";
          s6StateDirectory = config.stateDirectory;
          s6TreeOwner = treeOwner;
        };
      };
    in
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether the host registers and applies this user-owned s6 tree.";
        };

        owner = mkOption {
          type = types.str;
          default = name;
          description = "Unix account that owns the tree and runs its services.";
        };

        homeDirectory = mkOption {
          type = types.str;
          default = lib.attrByPath [ config.owner "home" ] (
            if isDarwin then "/Users/${config.owner}" else "/home/${config.owner}"
          ) hostUsers;
          description = "HOME and working directory for services in this tree.";
        };

        stateDirectory = mkOption {
          type = types.str;
          default = "${config.homeDirectory}/.local/state/nix-supervise";
          description = "Persistent logs and generation-selected configuration for this tree.";
        };

        services = mkOption {
          type = types.attrsOf modularServices.serviceSubmodule;
          default = { };
          visible = "shallow";
          description = "Portable modular services rendered into this user's s6-rc database.";
        };

      };
    }
  );

  renderUserTree =
    treeName: tree:
    let
      treeContract = treeContractLibrary.mkUser {
        name = treeName;
        ownerName = tree.owner;
        ownerHome = tree.homeDirectory;
        root = cfg.userRuntimeRoot;
        inherit (tree) stateDirectory;
      };
      renderedServices = import ../lib/render-services.nix {
        inherit lib pkgs treeContract;
        s6Package = projectPackages.s6;
        s6RcPackage = projectPackages.s6Rc;
        scope = "user";
        serviceDeclarations = if tree.enable then tree.services else { };
        producer = {
          kind = "host-system-user";
          name = treeName;
        };
      };
      runtimeDirectoryAssignment = treeContractLibrary.runtimeDirectoryAssignment {
        contract = treeContract;
        inherit pkgs;
      };
      applyProgramName = "nix-supervise-user-${treeName}-apply-current";
      applyPackage = pkgs.writeShellApplication {
        name = applyProgramName;
        runtimeInputs = [
          pkgs.coreutils
          projectPackages.applyProgram
        ];
        text = ''
          ${runtimeDirectoryAssignment}
          exec nix-supervise-apply \
            ${lib.escapeShellArg renderedServices.serviceBundle} \
            "$tree_runtime_directory" \
            ${lib.escapeShellArg tree.stateDirectory}
        '';
      };
    in
    {
      inherit
        applyPackage
        applyProgramName
        renderedServices
        treeContract
        ;
    };

  renderedUserTrees = lib.mapAttrs renderUserTree cfg.users;
  enabledUserTrees = lib.filterAttrs (
    treeName: _tree: cfg.users.${treeName}.enable
  ) renderedUserTrees;
  enabledTreeOwners = map (treeName: cfg.users.${treeName}.owner) (lib.attrNames enabledUserTrees);

  serviceAssertions = lib.concatLists (
    lib.mapAttrsToList (
      treeName: tree:
      lib.concatLists (
        lib.mapAttrsToList (
          serviceName: service:
          portableServiceLibrary.getAssertions (
            options.supervision.users.loc
            ++ [
              treeName
              "services"
              serviceName
            ]
          ) service
        ) tree.services
      )
    ) cfg.users
  );

  serviceWarnings = lib.concatLists (
    lib.mapAttrsToList (
      treeName: tree:
      lib.concatLists (
        lib.mapAttrsToList (
          serviceName: service:
          portableServiceLibrary.getWarnings (
            options.supervision.users.loc
            ++ [
              treeName
              "services"
              serviceName
            ]
          ) service
        ) tree.services
      )
    ) cfg.users
  );
in
{
  imports = [ ./user-runtime-root.nix ];

  options.supervision = {
    users = mkOption {
      type = types.attrsOf userTreeType;
      default = { };
      description = "User-owned s6 service trees declared by the selected system generation.";
    };

    userApplyPackages = mkOption {
      type = types.attrsOf types.package;
      readOnly = true;
      internal = true;
      description = "Generated system-generation apply packages keyed by user tree.";
    };
  };

  config = {
    assertions = serviceAssertions ++ [
      {
        assertion = cfg.userRuntimeRoot != "/" && lib.hasPrefix "/" cfg.userRuntimeRoot;
        message = "supervision.userRuntimeRoot must be a non-root absolute path";
      }
      {
        assertion = builtins.length enabledTreeOwners == builtins.length (lib.unique enabledTreeOwners);
        message = "enabled supervision.users entries must have unique owners";
      }
      {
        assertion = lib.all (treeName: builtins.match "[A-Za-z0-9_][A-Za-z0-9_-]*" treeName != null) (
          lib.attrNames cfg.users
        );
        message = "supervision.users names must match [A-Za-z0-9_][A-Za-z0-9_-]*";
      }
    ];

    warnings = serviceWarnings;

    environment.systemPackages = lib.mapAttrsToList (
      _: rendered: rendered.applyPackage
    ) enabledUserTrees;

    supervision.userApplyPackages = lib.mapAttrs (_: rendered: rendered.applyPackage) enabledUserTrees;

    services.nix-supervise.hostAdapter.trees = lib.mapAttrs (
      treeName: rendered:
      let
        tree = cfg.users.${treeName};
      in
      hostAdapterLibrary.treeFromContract {
        contract = rendered.treeContract;
        applyCommand = [ "/run/current-system/sw/bin/${rendered.applyProgramName}" ];
        applyEnvironment = {
          HOME = tree.homeDirectory;
          USER = tree.owner;
        };
        applyTriggers = [ rendered.renderedServices.serviceBundle ];
      }
    ) enabledUserTrees;
  };
}
