{
  projectFlake ? builtins.getFlake (toString ../.),
  system ? builtins.currentSystem,
  pkgs ? import projectFlake.inputs.nixpkgs { inherit system; },
  testRootDirectory ? builtins.getEnv "NIX_SUPERVISE_E2E_ROOT",
  treeOwner ? {
    name = builtins.getEnv "NIX_SUPERVISE_E2E_USER";
    homeDirectory = builtins.getEnv "NIX_SUPERVISE_E2E_USER_HOME";
  },
  includeExpandedService ? builtins.getEnv "NIX_SUPERVISE_E2E_VARIANT" == "expanded",
  includeFailingService ? builtins.getEnv "NIX_SUPERVISE_E2E_VARIANT" == "failing",
  observationUser ? builtins.getEnv "NIX_SUPERVISE_E2E_OBSERVER",
}:

let
  homeConfiguration = projectFlake.inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [
      projectFlake.homeManagerModules.default
      {
        home = {
          inherit (treeOwner) homeDirectory;
          username = treeOwner.name;
          stateVersion = "26.05";
        };

        supervision = {
          stateDirectory = "${testRootDirectory}/state";
          tree.runtimeRoot = "${testRootDirectory}/runtime";
          services = {
            initialize = {
              process.argv = [
                "${pkgs.bash}/bin/bash"
                "-c"
                "printf 'oneshot-ran' > ${pkgs.lib.escapeShellArg "${testRootDirectory}/observed-oneshot"}"
              ];
              s6 = {
                type = "oneshot";
                oneshotDown = [
                  "${pkgs.bash}/bin/bash"
                  "-c"
                  "printf 'oneshot-stopped' > ${pkgs.lib.escapeShellArg "${testRootDirectory}/observed-oneshot-down"}"
                ];
              };
            };

            stable = {
              process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
              s6 = {
                dependencies.initialize = { };
                downSignal = "TERM";
                lockFd = 9;
                timeoutDown = 4000;
                timeoutFinish = 3000;
                timeoutKill = 2000;
                timeoutUp = 5000;
              }
              // pkgs.lib.optionalAttrs (observationUser != "") {
                observableBy.users = [ observationUser ];
              };
            };

            restartable =
              { config, ... }:
              {
                process.argv = [
                  "${pkgs.bash}/bin/bash"
                  "-c"
                  ''
                    printf '%s' "$TEST_TOKEN" > ${pkgs.lib.escapeShellArg "${testRootDirectory}/observed-environment"}
                    cp ${pkgs.lib.escapeShellArg config.configData."message.txt".path} \
                      ${pkgs.lib.escapeShellArg "${testRootDirectory}/observed-configuration"}
                    printf 'restartable-log\n'
                    printf '\n' >&3
                    exec ${pkgs.coreutils}/bin/sleep infinity
                  ''
                ];
                configData."message.txt".text = "configuration-from-nix\n";
                s6 = {
                  notificationFd = 3;
                  passEnvironment = [ "TEST_TOKEN" ];
                  restartOnChange = true;
                };
              };

            manual = {
              process.argv = [
                "${pkgs.bash}/bin/bash"
                "-c"
                "printf 'manual-started' > ${pkgs.lib.escapeShellArg "${testRootDirectory}/observed-manual"}; exec ${pkgs.coreutils}/bin/sleep infinity"
              ];
              s6.autostart = false;
            };
          }
          // pkgs.lib.optionalAttrs includeExpandedService {
            expanded.process.argv = [
              "${pkgs.coreutils}/bin/sleep"
              "infinity"
            ];
          }
          // pkgs.lib.optionalAttrs includeFailingService {
            failing = {
              process.argv = [ "${pkgs.coreutils}/bin/false" ];
              s6.type = "oneshot";
            };
          };
        };
      }
    ];
  };
in
homeConfiguration.config.supervision.applyPackage
