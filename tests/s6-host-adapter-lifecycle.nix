{
  pkgs,
  self,
  system,
}:
let
  inherit (pkgs) lib;
  packages = self.packages.${system};
  adapter = self.lib.hostAdapter { inherit lib pkgs; };
  root = "/tmp/ns-compose";
  script = name: text: [ (toString (pkgs.writeShellScript name text)) ];
  evaluate =
    directory: services:
    (self.lib.evalSystemServices {
      inherit pkgs;
      modules = [
        {
          supervision.system = {
            tree.runtimeDirectory = directory;
            stateDirectory = "${directory}-state";
            services = lib.mapAttrs (
              _: service:
              lib.recursiveUpdate service {
                s6.execution.homeDirectory = root;
              }
            ) services;
          };
        }
      ];
    }).config.supervision.system;
  child =
    directory:
    evaluate directory {
      marker = {
        process.argv = script "child-up" "true";
        s6 = {
          type = "oneshot";
          oneshotDown = script "child-down" "echo child-down >> ${root}/events";
        };
      };
      worker = {
        process.argv = script "child-worker" ''
          echo "$$" > ${root}/worker-pid
          printf '\n' >&3
          exec ${pkgs.coreutils}/bin/sleep infinity
        '';
        s6 = {
          notificationFd = 3;
          dependencies.marker = { };
        };
      };
    };
  makeParent =
    variant:
    let
      directory = "${root}/${
        if variant == "moved" then
          "child-b"
        else if variant == "stalled" then
          "stalled"
        else
          "child-a"
      }";
      cfg = child directory;
      apply = script "apply-child" ''
        set -eu
        test -e ${root}/home-ready
        test -e ${root}/daemon-ready
        test -e ${directory}/scan-ready
        printf '%s\n' "$GENERATION" > ${root}/generation
        exec ${cfg.applyPackage}/bin/nix-supervise-system-apply-current
      '';
      rendered = adapter.renderS6Services {
        treeName = "child";
        treeRunner = packages.treeRunner;
        # Exercise the exported helpers together without supplying the
        # timeout defaults that host module evaluation normally inserts.
        tree =
          (adapter.treeFromContract {
            contract = cfg.treeContract;
            applyCommand =
              if variant == "failed" then
                script "failed-child-apply" "exit 42"
              else if variant == "stalled" then
                script "empty-child-apply" "true"
              else
                apply;
            applyEnvironment.GENERATION = variant;
          })
          // lib.optionalAttrs (variant == "stalled") { shutdownTimeoutMs = 1; };
        treeDependencies.home = { };
        applyDependencies.daemon = { };
      };
    in
    (evaluate "${root}/parent" (
      {
        home = {
          process.argv = script "home-up" "touch ${root}/home-ready";
          s6 = {
            type = "oneshot";
            oneshotDown = script "home-down" "echo parent-down >> ${root}/events";
          };
        };
        daemon = {
          process.argv = script "daemon-up" "touch ${root}/daemon-ready";
          s6.type = "oneshot";
        };
      }
      // lib.optionalAttrs (variant != "removed") rendered.services
    )).applyPackage;
  variants = pkgs.linkFarm "parent-generations" (
    map
      (name: {
        inherit name;
        path = makeParent name;
      })
      [
        "base"
        "failed"
        "refreshed"
        "moved"
        "removed"
        "stalled"
      ]
  );
  closure = pkgs.closureInfo { rootPaths = [ variants ]; };
in
pkgs.vmTools.runInLinuxVM (
  pkgs.runCommand "nix-supervise-s6-host-adapter-lifecycle"
    {
      nativeBuildInputs = [
        pkgs.bash
        pkgs.coreutils
        (lib.getBin pkgs.nix)
        packages.runtimeTools
      ];
    }
    ''
      # The bundles are already built. Register them in a private database so
      # apply can create real GC roots without a recursive host-daemon socket.
      export NIX_REMOTE=local NIX_STATE_DIR="$TMPDIR/nix-state" NIX_LOG_DIR="$TMPDIR/nix-log"
      nix-store --load-db < ${closure}/registration
      # vmTools supplies root in /etc/passwd, but no group database.
      printf 'root:x:0:\n' > /etc/group
      printf 'passwd: files\ngroup: files\n' > /etc/nsswitch.conf
      bash ${./run-s6-host-adapter.sh} ${variants} ${root}
      touch "$out"
    ''
)
