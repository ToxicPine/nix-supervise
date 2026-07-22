{
  lib,
  pkgs,
  ...
}:

let
  platformLibrary = import ../lib/platform.nix;
in
{
  options.supervision.userRuntimeRoot = lib.mkOption {
    type = lib.types.str;
    default = platformLibrary.defaultUserRuntimeRoot pkgs.stdenv.hostPlatform;
    description = "Canonical parent of uid-named user supervision trees.";
  };
}
