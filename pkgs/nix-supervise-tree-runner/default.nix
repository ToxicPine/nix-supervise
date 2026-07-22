{
  coreutils,
  s6,
  s6-rc,
  symlinkJoin,
  writeShellApplication,
}:

let
  commonRuntimeInputs = [
    coreutils
    s6
    s6-rc
  ];

  treeRunOwned = writeShellApplication {
    name = "nix-supervise-tree-run-owned";
    runtimeInputs = commonRuntimeInputs;
    text = builtins.readFile ./tree-run-owned.sh;
  };

  treeWait = writeShellApplication {
    name = "nix-supervise-tree-wait";
    runtimeInputs = commonRuntimeInputs;
    text = builtins.readFile ./tree-wait.sh;
  };

  treeRun = writeShellApplication {
    name = "nix-supervise-tree-run";
    runtimeInputs = commonRuntimeInputs ++ [ treeRunOwned ];
    text = builtins.readFile ./tree-run.sh;
  };

  treeApplyAs = writeShellApplication {
    name = "nix-supervise-tree-apply-as";
    runtimeInputs = commonRuntimeInputs ++ [ treeWait ];
    text = builtins.readFile ./tree-apply-as.sh;
  };
in
symlinkJoin {
  name = "nix-supervise-tree-runner";
  paths = [
    treeApplyAs
    treeRun
    treeRunOwned
    treeWait
  ];
}
