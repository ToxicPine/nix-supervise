{ lib }:

let
  encodeServiceComponent = component: "${toString (builtins.stringLength component)}-${component}";
  validServiceComponent = component: builtins.match "[A-Za-z0-9_][A-Za-z0-9_-]*" component != null;
in
{
  inherit encodeServiceComponent validServiceComponent;

  serviceNameFromOptionPath =
    prefix: optionPath: prefix + lib.concatMapStringsSep "-" encodeServiceComponent optionPath;

  optionPathFromServiceReference = reference: lib.splitString "." reference;

  validServiceReference =
    reference:
    let
      optionPath = lib.splitString "." reference;
    in
    optionPath != [ ] && lib.all validServiceComponent optionPath;
}
