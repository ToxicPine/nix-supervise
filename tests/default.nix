{
  home-manager,
  microvm,
  nix-darwin,
  nixpkgs,

  pkgs,
  self,
  system,
}:

let
  inherit (pkgs) lib;
  projectPackages = self.packages.${system};
  hostAdapterLibrary = import ../lib/host-adapter.nix { inherit lib pkgs; };
  treeContractLibrary = import ../lib/supervision-tree-contract.nix { inherit lib; };
  testHomeDirectory =
    if pkgs.stdenv.hostPlatform.isDarwin then "/Users/test-user" else "/home/test-user";
  sourceForFormatting = pkgs.nix-gitignore.gitignoreFilterSource lib.cleanSourceFilter [ ] ../.;
  mkEvaluationCheck =
    name:
    pkgs.runCommand name { } ''
      touch "$out"
    '';

  lifecycleTestRoot = "/tmp/nix-supervise-lifecycle-${system}";
  mkLifecycleApplyPackage =
    {
      includeExpandedService ? false,
      includeFailingService ? false,
    }:
    import ./home-manager-lifecycle-fixture.nix {
      inherit
        includeExpandedService
        includeFailingService
        pkgs
        system
        ;
      projectFlake = self;
      testRootDirectory = lifecycleTestRoot;
      treeOwner = {
        name = "root";
        homeDirectory = lifecycleTestRoot;
      };
      observationUser = "";
    };
  baseLifecycleApplyPackage = mkLifecycleApplyPackage { };
  expandedLifecycleApplyPackage = mkLifecycleApplyPackage { includeExpandedService = true; };
  failingLifecycleApplyPackage = mkLifecycleApplyPackage { includeFailingService = true; };

  shellScriptSource = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.fileFilter (file: file.hasExt "sh") ../.;
  };

  sampleHomeConfiguration = home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [
      self.homeManagerModules.default
      {
        home = {
          username = "test-user";
          homeDirectory = testHomeDirectory;
          stateVersion = "26.05";
        };

        supervision.services = {
          setup = {
            process.argv = [ "${pkgs.coreutils}/bin/true" ];
            s6.type = "oneshot";
          };

          database = {
            process.argv = [
              "${pkgs.coreutils}/bin/sleep"
              "infinity"
            ];
            s6 = {
              dependencies.setup = { };
              observableBy.users = [ "root" ];
            };
          };

          api = {
            process.argv = [
              "${pkgs.coreutils}/bin/sleep"
              "infinity"
            ];
            s6 = {
              dependencies.database = { };
              passEnvironment = [ "TEST_TOKEN" ];
              restartOnChange = true;
            };
          };

          group.services.worker.process.argv = [
            "${pkgs.coreutils}/bin/sleep"
            "infinity"
          ];
        };
      }
    ];
  };

  homeModuleEvaluation =
    assert sampleHomeConfiguration.config.supervision.applyOnActivation;
    assert
      sampleHomeConfiguration.config.supervision.services.database.s6.runtimeName == "user-8-database";
    assert
      sampleHomeConfiguration.config.supervision.services.group.services.worker.s6.runtimeName
      == "user-5-group-6-worker";
    mkEvaluationCheck "nix-supervise-home-module-evaluation";

  renderedServiceSet = import ../lib/render-services.nix {
    inherit lib pkgs;
    s6Package = projectPackages.s6;
    s6RcPackage = projectPackages.s6Rc;
    scope = "user";
    serviceDeclarations = sampleHomeConfiguration.config.supervision.services;
    producer = {
      kind = "test";
      name = "rendered-sample";
    };
    treeContract = treeContractLibrary.mkUser {
      name = "test-user";
      ownerName = "test-user";
      ownerHome = sampleHomeConfiguration.config.home.homeDirectory;
      root =
        if pkgs.stdenv.hostPlatform.isDarwin then
          "/private/var/run/nix-supervise/users"
        else
          "/run/nix-supervise/users";
      stateDirectory = sampleHomeConfiguration.config.supervision.stateDirectory;
    };
  };

  manifestGraphEvaluation =
    let
      inherit (renderedServiceSet) manifest;
    in
    assert
      manifest.tree == {
        name = "test-user";
        owner = "test-user";
        scope = "user";
      };
    assert
      manifest.producer == {
        kind = "test";
        name = "rendered-sample";
      };
    assert manifest.crossUserDependencies == [ ];
    assert
      lib.mapAttrs (_: service: {
        inherit (service)
          crossUserDependencies
          dependencies
          optionPath
          type
          ;
      }) manifest.services == {
        "user-3-api" = {
          crossUserDependencies = [ ];
          dependencies = [ "user-8-database" ];
          optionPath = "api";
          type = "longrun";
        };
        "user-5-group-6-worker" = {
          crossUserDependencies = [ ];
          dependencies = [ ];
          optionPath = "group.worker";
          type = "longrun";
        };
        "user-5-setup" = {
          crossUserDependencies = [ ];
          dependencies = [ ];
          optionPath = "setup";
          type = "oneshot";
        };
        "user-8-database" = {
          crossUserDependencies = [ ];
          dependencies = [ "user-5-setup" ];
          optionPath = "database";
          type = "longrun";
        };
      };
    mkEvaluationCheck "nix-supervise-manifest-graph-evaluation";

  invalidHomeConfigurationModules = [
    {
      supervision.services."bad/name".process.argv = [ "${pkgs.coreutils}/bin/true" ];
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6.passEnvironment = [ "BAD-NAME" ];
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6.observableBy.groups = [ "bad/group" ];
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6.permanentFailure.onRepeatedFailure = {
          causes = [ ];
          maxFailures = 2;
          windowSeconds = 10;
        };
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6 = {
          killProcessGroup = true;
          timeoutKill = 0;
        };
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6.oneshotDown = [ "${pkgs.coreutils}/bin/true" ];
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        s6 = {
          observableBy.users = [ "root" ];
          type = "oneshot";
        };
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        configData."../escape".text = "invalid";
      };
    }
    {
      supervision.services.test = {
        process.argv = [ "${pkgs.coreutils}/bin/true" ];
        configData = {
          Name.text = "first";
          name.text = "second";
        };
      };
    }
  ];

  configurationIsRejected =
    invalidModule:
    let
      invalidConfiguration = home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = [
          self.homeManagerModules.default
          {
            home = {
              username = "test-user";
              homeDirectory = testHomeDirectory;
              stateVersion = "26.05";
            };
          }
          invalidModule
        ];
      };
    in
    !(builtins.tryEval invalidConfiguration.activationPackage.drvPath).success;

  schemaValidation =
    assert lib.all configurationIsRejected invalidHomeConfigurationModules;
    mkEvaluationCheck "nix-supervise-schema-validation";

  hostAdapterValidation =
    let
      userTree = owner: {
        inherit owner;
        runtime = {
          kind = "user";
          location = "/run/nix-supervise/users";
        };
      };
    in
    assert hostAdapterLibrary.treesHaveUniqueRuntimeDirectories {
      alice = userTree "alice";
      bob = userTree "bob";
    };
    assert
      !hostAdapterLibrary.treesHaveUniqueRuntimeDirectories {
        first = userTree "alice";
        second = userTree "alice";
      };
    mkEvaluationCheck "nix-supervise-host-adapter-validation";

  standaloneSystemServicesEvaluation =
    let
      generationModule =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          options.generation = lib.mkOption { type = lib.types.package; };
          config.generation = pkgs.runCommand "standalone-system-generation" { } ''
            mkdir -p "$out/bin"
            ln -s ${config.supervision.system.applyPackage}/bin/nix-supervise-system-apply-current "$out/bin/apply"
            ln -s ${config.supervision.system.serviceBundle} "$out/service-bundle"
          '';
        };
      evaluation = self.lib.evalSystemServices {
        inherit pkgs;
        modules = [
          generationModule
          {
            supervision.system = {
              stateDirectory = "/data/supervision";
              services.database.process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
            };
          }
        ];
      };
      systemConfiguration = evaluation.config.supervision.system;
      rejected = self.lib.evalSystemServices {
        inherit pkgs;
        modules = [
          generationModule
          { supervision.system.tree.runtimeDirectory = "/run/nix-supervise/users/system"; }
        ];
      };
      rejectedByModule = self.lib.evalSystemServices {
        inherit pkgs;
        modules = [
          generationModule
          {
            assertions = [
              {
                assertion = false;
                message = "invalid downstream configuration";
              }
            ];
          }
        ];
      };
    in
    assert systemConfiguration.treeContract.runtime.path == "/run/nix-supervise/system";
    assert systemConfiguration.treeContract.stateDirectory == "/data/supervision";
    assert systemConfiguration.services.database.s6.runtimeName == "system-8-database";
    assert lib.hasSuffix "/bin/nix-supervise-system-apply-current" (
      lib.getExe' systemConfiguration.applyPackage "nix-supervise-system-apply-current"
    );
    assert !(builtins.tryEval rejected.config.supervision.system.applyPackage.drvPath).success;
    assert (builtins.tryEval evaluation.config.generation.drvPath).success;
    assert !(builtins.tryEval rejected.config.generation.drvPath).success;
    assert !(builtins.tryEval rejectedByModule.config.generation.drvPath).success;
    mkEvaluationCheck "nix-supervise-standalone-system-services-evaluation";

  s6HostAdapterEvaluation =
    let
      adapterArguments = {
        treeName = "alice";
        treeRunner = projectPackages.treeRunner;
        tree = {
          owner = "alice";
          runtime = {
            kind = "user";
            location = "/run/nix-supervise/users";
          };
          applyCommand = [ "/run/current-system/sw/bin/nix-supervise-user-alice-apply-current" ];
          applyEnvironment.HOME = "/home/alice";
          applyTriggers = [ ];
          shutdownTimeoutMs = 30000;
          startTimeoutMs = 30000;
        };
        applyDependencies.nix-daemon = { };
      };
      rendered = hostAdapterLibrary.renderS6Services adapterArguments;
      evaluation = self.lib.evalSystemServices {
        inherit pkgs;
        modules = [ { supervision.system.services = rendered.services; } ];
      };
      treeService = evaluation.config.supervision.system.services.${rendered.treeService};
      applyService = evaluation.config.supervision.system.services.${rendered.applyService};
    in
    assert rendered.treeService == "tree-alice";
    assert rendered.applyService == "apply-alice";
    assert lib.elem "-n" treeService.process.argv;
    assert treeService.s6.notificationFd == 3;
    assert treeService.s6.timeoutKill == 40000;
    assert applyService.s6.type == "oneshot";
    assert applyService.s6.restartOnChange;
    assert applyService.s6.timeoutUp == 0;
    assert lib.elem "HOME=/home/alice" applyService.process.argv;
    assert
      builtins.attrNames applyService.s6.dependencies == [
        "nix-daemon"
        "tree-alice"
      ];
    mkEvaluationCheck "nix-supervise-s6-host-adapter-evaluation";

  s6HostAdapterRefresh =
    let
      triggerA = pkgs.writeText "host-apply-trigger" "first generation";
      triggerB = pkgs.writeText "host-apply-trigger" "second generation";
      mkBundle =
        command: trigger:
        (self.lib.evalSystemServices {
          inherit pkgs;
          modules = [
            {
              supervision.system.services =
                (hostAdapterLibrary.renderS6Services {
                  treeName = "alice";
                  treeRunner = projectPackages.treeRunner;
                  tree = {
                    owner = "alice";
                    runtime = {
                      kind = "user";
                      location = "/run/nix-supervise/users";
                    };
                    applyCommand = [ command ];
                    applyEnvironment = { };
                    applyTriggers = [ trigger ];
                    shutdownTimeoutMs = 30000;
                    startTimeoutMs = 30000;
                  };
                }).services;
            }
          ];
        }).config.supervision.system.serviceBundle;
      original = mkBundle "/run/current-system/bin/apply-child" triggerA;
      changedTrigger = mkBundle "/run/current-system/bin/apply-child" triggerB;
      changedCommand = mkBundle "/run/current-system/bin/apply-child-v2" triggerA;
    in
    pkgs.runCommand "nix-supervise-s6-host-adapter-refresh" { nativeBuildInputs = [ pkgs.jq ]; } ''
      # Check the actual renderer/apply contract: child activation must restart,
      # while a change to its generation must leave the supervising scan alone.
      for updated in ${changedTrigger} ${changedCommand}; do
        jq -e --slurpfile previous ${original}/manifest.json '
          def service($name): .services[] | select(.optionPath == $name);
          (service("apply-alice") | .restartOnChange) and
          ((service("apply-alice") | .definitionHash) !=
           ($previous[0] | service("apply-alice") | .definitionHash)) and
          (service("tree-alice") == ($previous[0] | service("tree-alice")))
        ' "$updated/manifest.json"
      done
      touch "$out"
    '';

  nixosEvaluation =
    let
      configuration = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          self.nixosModules.default
          {
            system.stateVersion = "26.05";
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "none";
              fsType = "ext4";
            };
            users = {
              users = {
                worker = {
                  isSystemUser = true;
                  group = "worker";
                };
                alice.isNormalUser = true;
              };
              groups.worker = { };
            };
            supervision = {
              users.alice.services.worker.process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
              users.disabled.enable = false;

              system.services.database = {
                process.argv = [
                  "${pkgs.coreutils}/bin/sleep"
                  "infinity"
                ];
                s6.execution = {
                  user = "worker";
                  group = "worker";
                };
              };
            };
          }
        ];
      };
      treeUnit = configuration.config.systemd.services.nix-supervise-tree-system;
      applyUnit = configuration.config.systemd.services.nix-supervise-apply-system;
      userTreeUnit = configuration.config.systemd.services.nix-supervise-tree-alice;
      userApplyUnit = configuration.config.systemd.services.nix-supervise-apply-alice;
    in
    assert lib.hasPrefix "/run/current-system/sw/bin/nix-supervise-tree-run "
      treeUnit.serviceConfig.ExecStart;
    assert treeUnit.serviceConfig.KillMode == "mixed";
    assert treeUnit.serviceConfig.TimeoutStopSec == "40s";
    assert applyUnit.requires == [ "nix-supervise-tree-system.service" ];
    assert applyUnit.wants == [ "nix-daemon.socket" ];
    assert lib.elem "nix-daemon.socket" applyUnit.after;
    assert builtins.length applyUnit.restartTriggers == 2;
    assert lib.hasPrefix "/run/current-system/sw/bin/nix-supervise-tree-run "
      userTreeUnit.serviceConfig.ExecStart;
    assert
      configuration.config.services.nix-supervise.hostAdapter.trees.alice.applyCommand
      == [ "/run/current-system/sw/bin/nix-supervise-user-alice-apply-current" ];
    assert !lib.hasInfix "home-manager" (toString userApplyUnit.serviceConfig.ExecStart);
    assert !(builtins.hasAttr "disabled" configuration.config.services.nix-supervise.hostAdapter.trees);
    assert !(builtins.hasAttr "disabled" configuration.config.supervision.userApplyPackages);
    mkEvaluationCheck "nix-supervise-nixos-module-evaluation";

  nixosUserServicesEvaluation =
    let
      configuration = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          self.nixosModules.userServices
          {
            system.stateVersion = "26.05";
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "none";
              fsType = "ext4";
            };
            users.users.alice.isNormalUser = true;
            supervision.users.alice.services.worker.process.argv = [
              "${pkgs.coreutils}/bin/sleep"
              "infinity"
            ];
          }
        ];
      };
    in
    assert configuration.config.systemd.services ? nix-supervise-tree-alice;
    assert configuration.config.systemd.services ? nix-supervise-apply-alice;
    mkEvaluationCheck "nix-supervise-nixos-user-services-evaluation";

  nixosHomeManagerServicesEvaluation =
    let
      configuration = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          home-manager.nixosModules.home-manager
          self.nixosModules.homeManagerServices
          {
            system.stateVersion = "26.05";
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "none";
              fsType = "ext4";
            };
            users.users.alice.isNormalUser = true;

            home-manager.useGlobalPkgs = true;
            home-manager.users.alice = {
              home.stateVersion = "26.05";
              supervision.services.worker = {
                process.argv = [
                  "${pkgs.coreutils}/bin/sleep"
                  "infinity"
                ];
                s6.passEnvironment = [ "TEST_TOKEN" ];
              };
            };

            services.nix-supervise.homeManager.users.alice.applyEnvironment.TEST_TOKEN = "boot-value";

          }
        ];
      };
      home = configuration.config.home-manager.users.alice;
      tree = configuration.config.services.nix-supervise.hostAdapter.trees.alice;
      treeUnit = configuration.config.systemd.services.nix-supervise-tree-alice;
      applyUnit = configuration.config.systemd.services.nix-supervise-apply-alice;
    in
    assert !home.supervision.applyOnActivation;
    assert tree.owner == "alice";
    assert
      tree.runtime == {
        kind = "user";
        location = "/run/nix-supervise/users";
      };
    assert
      tree.applyCommand == [
        "${home.supervision.applyPackage}/bin/nix-supervise-apply-current"
      ];
    assert tree.applyTriggers == [ home.supervision.applyPackage ];
    assert
      tree.applyEnvironment == {
        HOME = "/home/alice";
        TEST_TOKEN = "boot-value";
        USER = "alice";
      };
    assert applyUnit.requires == [ "nix-supervise-tree-alice.service" ];
    assert lib.hasPrefix "/run/current-system/sw/bin/nix-supervise-tree-run "
      treeUnit.serviceConfig.ExecStart;
    mkEvaluationCheck "nix-supervise-nixos-home-manager-services-evaluation";

  nixosMissingHomeManagerUserValidation =
    let
      configuration = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          home-manager.nixosModules.home-manager
          self.nixosModules.homeManagerServices
          {
            system.stateVersion = "26.05";
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "none";
              fsType = "ext4";
            };
            users.users.alice.isNormalUser = true;
            services.nix-supervise.homeManager.users.alice.enable = true;
          }
        ];
      };
    in
    assert !(builtins.tryEval configuration.config.system.build.toplevel.drvPath).success;
    mkEvaluationCheck "nix-supervise-nixos-missing-home-manager-user-validation";

  darwinEvaluation =
    let
      configuration = nix-darwin.lib.darwinSystem {
        inherit system;
        modules = [
          self.darwinModules.userServices
          {
            system.stateVersion = 6;
            users.users.alice = {
              home = "/Users/alice";
              uid = 501;
            };
            supervision.users.alice.services.database.process.argv = [
              "${pkgs.coreutils}/bin/sleep"
              "infinity"
            ];
          }
        ];
      };
      treeDaemon = configuration.config.launchd.daemons.nix-supervise-tree-alice;
      applyDaemon = configuration.config.launchd.daemons.nix-supervise-apply-alice;
    in
    assert lib.hasPrefix "/run/current-system/sw/bin/nix-supervise-tree-run " treeDaemon.command;
    assert treeDaemon.serviceConfig.KeepAlive;
    assert !treeDaemon.serviceConfig.AbandonProcessGroup;
    assert treeDaemon.serviceConfig.ExitTimeOut == 40;
    assert applyDaemon.serviceConfig.RunAtLoad;
    assert !applyDaemon.serviceConfig.KeepAlive.SuccessfulExit;
    assert applyDaemon.serviceConfig.ThrottleInterval == 5;
    assert
      configuration.config.services.nix-supervise.hostAdapter.trees.alice.applyCommand
      == [ "/run/current-system/sw/bin/nix-supervise-user-alice-apply-current" ];
    assert !lib.hasInfix "home-manager" applyDaemon.command;
    assert applyDaemon.serviceConfig.EnvironmentVariables.HOME == "/Users/alice";
    assert applyDaemon.serviceConfig.EnvironmentVariables ? NIX_SUPERVISE_GENERATION_FINGERPRINT;
    mkEvaluationCheck "nix-supervise-darwin-module-evaluation";

  darwinHomeManagerServicesEvaluation =
    let
      configuration = nix-darwin.lib.darwinSystem {
        inherit system;
        modules = [
          home-manager.darwinModules.home-manager
          self.darwinModules.homeManagerServices
          {
            system.stateVersion = 6;
            users.users.alice = {
              home = "/Users/alice";
              uid = 501;
            };

            home-manager.useGlobalPkgs = true;
            home-manager.users.alice = {
              home.stateVersion = "26.05";
              supervision.services.worker.process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
            };

            services.nix-supervise.homeManager.users.alice.enable = true;

          }
        ];
      };
      home = configuration.config.home-manager.users.alice;
      tree = configuration.config.services.nix-supervise.hostAdapter.trees.alice;
      treeDaemon = configuration.config.launchd.daemons.nix-supervise-tree-alice;
      applyDaemon = configuration.config.launchd.daemons.nix-supervise-apply-alice;
    in
    assert !home.supervision.applyOnActivation;
    assert tree.owner == "alice";
    assert
      tree.runtime == {
        kind = "user";
        location = "/private/var/run/nix-supervise/users";
      };
    assert
      tree.applyCommand == [
        "${home.supervision.applyPackage}/bin/nix-supervise-apply-current"
      ];
    assert tree.applyTriggers == [ home.supervision.applyPackage ];
    assert
      tree.applyEnvironment == {
        HOME = "/Users/alice";
        USER = "alice";
      };
    assert treeDaemon.serviceConfig.KeepAlive;
    assert applyDaemon.serviceConfig.RunAtLoad;
    assert !applyDaemon.serviceConfig.KeepAlive.SuccessfulExit;
    mkEvaluationCheck "nix-supervise-darwin-home-manager-services-evaluation";

  darwinS6Smoke =
    pkgs.runCommand "nix-supervise-darwin-s6-smoke"
      {
        nativeBuildInputs = [ projectPackages.treeRunner ];
      }
      ''
        test_root="$TMPDIR/nix-supervise-smoke"
        tree_runtime_directory="$test_root/tree"
        tree_owner="$(id -un)"
        tree_pid=""

        cleanup() {
          if [[ -n "$tree_pid" ]] && kill -0 "$tree_pid" 2>/dev/null; then
            kill -TERM "$tree_pid" || true
            wait "$tree_pid" || true
          fi
        }
        trap cleanup EXIT

        nix-supervise-tree-run fixed "$tree_owner" "$tree_runtime_directory" &
        tree_pid=$!
        nix-supervise-tree-wait "$tree_runtime_directory" 5000
        kill -TERM "$tree_pid"
        wait "$tree_pid"
        tree_pid=""
        test ! -e "$tree_runtime_directory/scan-ready"
        touch "$out"
      '';

  lifecycle =
    pkgs.runCommand "nix-supervise-lifecycle"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
        ];
        requiredSystemFeatures = lib.optionals pkgs.stdenv.hostPlatform.isLinux [ "recursive-nix" ];
      }
      ''
        export NIX_SUPERVISE_E2E_ROOT=${lib.escapeShellArg lifecycleTestRoot}
        export NIX_SUPERVISE_E2E_TREE_OWNER=root
        bash ${./run-lifecycle.sh} \
          ${baseLifecycleApplyPackage} \
          ${expandedLifecycleApplyPackage} \
          ${failingLifecycleApplyPackage} \
          ${projectPackages.treeRunner} \
          ${projectPackages.s6} \
          ${pkgs.jq} \
          ${projectPackages.applyProgram}
        touch "$out"
      '';

  treeRunnerLifecycle =
    pkgs.runCommand "nix-supervise-tree-runner-lifecycle"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
        ];
      }
      ''
        export NIX_SUPERVISE_E2E_ROOT=/tmp/nix-supervise-tree-runner-${system}
        bash ${./run-tree-runner.sh} ${projectPackages.treeRunner}
        touch "$out"
      '';

  commonChecks = {
    acl-reconciler = projectPackages.aclReconciler;
    home-manager-bundle = sampleHomeConfiguration.config.supervision.applyPackage;
    home-manager-evaluation = homeModuleEvaluation;
    host-adapter-validation = hostAdapterValidation;
    inherit lifecycle;
    manifest-graph-evaluation = manifestGraphEvaluation;
    s6-host-adapter-evaluation = s6HostAdapterEvaluation;
    s6-host-adapter-refresh = s6HostAdapterRefresh;
    standalone-system-services-evaluation = standaloneSystemServicesEvaluation;
    inherit (projectPackages) runtimeTools;
    schema-validation = schemaValidation;
    tree-runner-lifecycle = treeRunnerLifecycle;

    source-format =
      pkgs.runCommand "nix-supervise-source-format" { nativeBuildInputs = [ pkgs.nixfmt ]; }
        ''
          cp -R ${sourceForFormatting} source
          chmod -R u+w source
          find source -name '*.nix' -print0 | xargs -0 nixfmt --check
          touch "$out"
        '';

    # Every repository shell script must pass shellcheck at default severity,
    # with no inline disable directives silencing findings.
    source-shellcheck =
      let
        shellcheckReport = pkgs.testers.shellcheck {
          name = "nix-supervise-shell-scripts";
          src = shellScriptSource;
        };
      in
      pkgs.runCommand "nix-supervise-source-shellcheck" { } ''
        if grep -rn 'shellcheck disable' ${shellScriptSource}; then
          echo "shellcheck disable directives are not permitted" >&2
          exit 1
        fi
        test -e ${shellcheckReport}
        touch "$out"
      '';
  };

  platformChecks =
    lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
      darwin-evaluation = darwinEvaluation;
      darwin-home-manager-services-evaluation = darwinHomeManagerServicesEvaluation;
      darwin-s6-smoke = darwinS6Smoke;
    }
    // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      nixos-evaluation = nixosEvaluation;
      nixos-home-manager-services-evaluation = nixosHomeManagerServicesEvaluation;
      nixos-missing-home-manager-user-validation = nixosMissingHomeManagerUserValidation;
      nixos-user-services-evaluation = nixosUserServicesEvaluation;
    };

  microvmChecks = lib.optionalAttrs (builtins.hasAttr system microvm.packages) {
    nixos-cross-user-microvm = import ./nixos-cross-user-microvm-test.nix {
      inherit
        home-manager
        microvm
        nixpkgs
        ;
      inherit
        pkgs
        self
        ;
    };
  };
in
commonChecks // platformChecks // microvmChecks
