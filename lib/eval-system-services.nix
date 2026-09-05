# Evaluate system-scope services outside NixOS: a container image, a
# hand-rolled host, or a test. Returns the evaluated configuration; failed
# assertions throw and warnings are shown when the configuration is accessed.
{
  pkgs,
  modules,
  specialArgs ? { },
}:

let
  inherit (pkgs) lib;

  checks =
    { lib, ... }:
    {
      options = {
        assertions = lib.mkOption {
          type = lib.types.listOf lib.types.unspecified;
          default = [ ];
          internal = true;
        };

        warnings = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          internal = true;
        };
      };
    };

  evaluated = lib.evalModules {
    modules = [
      checks
      ../modules/system-services.nix
    ]
    ++ modules;
    specialArgs = {
      inherit pkgs;
    }
    // specialArgs;
  };

  failedAssertions = map (assertion: assertion.message) (
    lib.filter (assertion: !assertion.assertion) evaluated.config.assertions
  );

  checked =
    value:
    if failedAssertions != [ ] then
      throw "nix-supervise: failed assertions:\n- ${lib.concatStringsSep "\n- " failedAssertions}"
    else
      lib.showWarnings evaluated.config.warnings value;
in
evaluated
// {
  # Check at the configuration boundary: downstream modules can derive their
  # own outputs from applyPackage or serviceBundle inside the module fixpoint.
  # Wrapping only those two exported attributes would leave such outputs unchecked.
  config = checked evaluated.config;
}
