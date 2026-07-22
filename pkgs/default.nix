{
  acl,
  callPackage,
  execline,
  lib,
  nix-gitignore,
  rustPlatform,
  s6,
  s6-rc,
  skalibs,
  stdenv,
  symlinkJoin,
}:

let
  # The s6 stack the supervised services run under. On Darwin it is rebuilt
  # against skalibs' poll(2) iopause backend; on Linux it is the unmodified
  # Nixpkgs stack.
  runtimeSkalibs =
    if stdenv.hostPlatform.isDarwin then
      skalibs.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./skalibs-darwin-poll.patch ];
      })
    else
      skalibs;
  runtimeExecline = execline.override { skalibs = runtimeSkalibs; };
  runtimeS6 = s6.override {
    execline = runtimeExecline;
    skalibs = runtimeSkalibs;
  };
  runtimeS6Rc = s6-rc.override {
    execline = runtimeExecline;
    s6 = runtimeS6;
    skalibs = runtimeSkalibs;
  };

  aclReconciler = rustPlatform.buildRustPackage {
    pname = "nix-supervise-acl";
    version = "0.1.0";
    src = nix-gitignore.gitignoreFilterSource lib.cleanSourceFilter [ ] ./nix-supervise-acl;
    cargoLock.lockFile = ./nix-supervise-acl/Cargo.lock;
    buildInputs = lib.optionals stdenv.hostPlatform.isLinux [ acl ];
    doCheck = true;
    meta = {
      description = "Exact-state cross-platform ACL reconciler for nix-supervise";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux ++ lib.platforms.darwin;
      mainProgram = "nix-supervise-acl";
    };
  };

  applyProgram = callPackage ./nix-supervise-apply {
    inherit aclReconciler;
    s6 = runtimeS6;
    s6-rc = runtimeS6Rc;
  };
  treeRunner = callPackage ./nix-supervise-tree-runner {
    s6 = runtimeS6;
    s6-rc = runtimeS6Rc;
  };
in
{
  inherit aclReconciler applyProgram treeRunner;

  s6 = runtimeS6;
  s6Rc = runtimeS6Rc;

  runtimeTools = symlinkJoin {
    name = "nix-supervise-runtime-tools";
    paths = [
      aclReconciler
      applyProgram
      treeRunner
      runtimeS6
      runtimeS6Rc
    ];
  };
}
