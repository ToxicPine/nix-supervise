{
  aclReconciler,
  coreutils,
  diffutils,
  jq,
  nix,
  s6,
  s6-rc,
  writeShellApplication,
}:

writeShellApplication {
  name = "nix-supervise-apply";
  runtimeInputs = [
    aclReconciler
    coreutils
    diffutils
    jq
    nix
    s6
    s6-rc
  ];
  text = builtins.readFile ./nix-supervise-apply.sh;
}
