{
  config,
  lib,
  ...
}:

let
  inherit (lib) mkOption types;
  homeManagerHostBootSettings = config.services.nix-supervise.homeManager;
  enabledUserHostBootConfigs = lib.filterAttrs (_: userHostBootConfig: userHostBootConfig.enable) (
    homeManagerHostBootSettings.users
  );
  homeManagerUserConfigs = config.home-manager.users;
  missingHomeManagerUserNames = lib.filter (
    userName: !(builtins.hasAttr userName homeManagerUserConfigs)
  ) (lib.attrNames enabledUserHostBootConfigs);
  userHostBootConfigsForConfiguredUsers = lib.filterAttrs (
    userName: _: builtins.hasAttr userName homeManagerUserConfigs
  ) enabledUserHostBootConfigs;

  userHostBootConfigType = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the host boots and applies this Home Manager user's s6 tree.";
      };

      applyEnvironment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Additional non-secret environment supplied when applying this user's services at boot.";
      };
    };
  };

  makeHostTreeForHomeManagerUser =
    userName: userHostBootConfig:
    let
      homeManagerUserConfig = homeManagerUserConfigs.${userName};
      homeManagerApplyPackage = homeManagerUserConfig.supervision.applyPackage;
    in
    {
      owner = homeManagerUserConfig.home.username;
      runtime = {
        kind = "user";
        location = homeManagerUserConfig.supervision.tree.runtimeRoot;
      };
      applyCommand = [ "${homeManagerApplyPackage}/bin/nix-supervise-apply-current" ];
      applyEnvironment = userHostBootConfig.applyEnvironment // {
        HOME = homeManagerUserConfig.home.homeDirectory;
        USER = homeManagerUserConfig.home.username;
      };
      applyTriggers = [ homeManagerApplyPackage ];
    };

  hostBootUnixUserNames = map (userName: homeManagerUserConfigs.${userName}.home.username) (
    lib.attrNames userHostBootConfigsForConfiguredUsers
  );

  disableActivationApplyForHostBootedTree =
    {
      lib,
      name,
      osConfig,
      ...
    }:
    let
      hostBootEnabled = osConfig.services.nix-supervise.homeManager.users.${name}.enable or false;
    in
    {
      supervision.applyOnActivation = lib.mkIf hostBootEnabled (lib.mkDefault false);
    };
in
{
  options.services.nix-supervise.homeManager.users = mkOption {
    type = types.attrsOf userHostBootConfigType;
    default = { };
    description = "Host boot settings for Home Manager users with s6 trees.";
  };

  config = {
    assertions = [
      {
        assertion = lib.all (userName: builtins.match "[A-Za-z0-9_][A-Za-z0-9_-]*" userName != null) (
          lib.attrNames enabledUserHostBootConfigs
        );
        message = "services.nix-supervise.homeManager.users names must match [A-Za-z0-9_][A-Za-z0-9_-]*";
      }
      {
        assertion = missingHomeManagerUserNames == [ ];
        message = "services.nix-supervise.homeManager.users must name users already declared under home-manager.users; missing: ${lib.concatStringsSep ", " missingHomeManagerUserNames}";
      }
      {
        assertion =
          builtins.length hostBootUnixUserNames == builtins.length (lib.unique hostBootUnixUserNames);
        message = "Home Manager host boot entries must resolve to unique Unix user names";
      }
      {
        assertion = lib.all (userName: !homeManagerUserConfigs.${userName}.supervision.applyOnActivation) (
          lib.attrNames userHostBootConfigsForConfiguredUsers
        );
        message = "Home Manager services restored at host boot cannot also be applied during Home Manager activation";
      }
    ];

    home-manager.sharedModules = [
      (import ./home-manager.nix)
      disableActivationApplyForHostBootedTree
    ];
    services.nix-supervise.hostAdapter.trees = lib.mapAttrs makeHostTreeForHomeManagerUser userHostBootConfigsForConfiguredUsers;
  };
}
