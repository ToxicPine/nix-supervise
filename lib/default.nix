{ lib }:

{
  # These imports are bound to this flake's lib.
  platform = import ./platform.nix;
  serviceNames = import ./service-names.nix { inherit lib; };
  supervisionTreeContract = import ./supervision-tree-contract.nix { inherit lib; };

  # Consumers supply pkgs to these functions.
  evalSystemServices = import ./eval-system-services.nix;
  hostAdapter = import ./host-adapter.nix;
  renderServices = import ./render-services.nix;
}
