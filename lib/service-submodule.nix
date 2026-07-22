{
  optionPathPrefix ? [ ],
  runtimeNamePrefix,
}:

{
  config,
  lib,
  name,
  s6Scope,
  s6StateDirectory,
  s6TreeOwner,
  ...
}:

let
  inherit (lib) mkOption types;
  serviceNames = import ./service-names.nix { inherit lib; };
  serviceOptionPath = optionPathPrefix ++ [ name ];
  runtimeName = serviceNames.serviceNameFromOptionPath runtimeNamePrefix serviceOptionPath;
  validAccountName = accountName: builtins.match "[A-Za-z_][A-Za-z0-9_-]*[$]?" accountName != null;
  validEnvironmentName = variableName: builtins.match "[A-Za-z_][A-Za-z0-9_]*" variableName != null;
  # Upstream s6-permafailon events grammar: exit codes, dashed code ranges,
  # and SIG-prefixed signal names.
  validPermanentFailureCause =
    cause: builtins.match "[0-9]{1,3}(-[0-9]{1,3})?|[Ss][Ii][Gg][A-Za-z0-9]+" cause != null;
  validConfigurationName =
    configurationName:
    let
      components = lib.splitString "/" configurationName;
    in
    configurationName != ""
    && !lib.hasPrefix "/" configurationName
    && lib.all (component: component != "" && component != "." && component != "..") components;
  enabledConfigurationNames = map (entry: lib.toLower entry.name) (
    lib.attrValues (lib.filterAttrs (_: value: value.enable) config.configData)
  );
in
{
  _class = "service";

  options = {
    s6 = {
      runtimeName = mkOption {
        type = types.str;
        readOnly = true;
        internal = true;
      };

      optionPath = mkOption {
        type = types.listOf types.str;
        readOnly = true;
        internal = true;
      };

      type = mkOption {
        type = types.enum [
          "longrun"
          "oneshot"
        ];
        default = "longrun";
        description = ''
          Upstream s6-rc service type. A longrun is a supervised daemon. A
          oneshot runs `process.argv` to completion during start-up (the
          upstream `up` script) and {option}`s6.oneshotDown` on stop; it has
          no supervisor, so supervision-only options do not apply to it.
        '';
      };

      oneshotDown = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = ''
          Stop command for oneshot services, rendered as the upstream s6-rc
          `down` script. It runs with the same directory, environment, and
          identity staging as the start command.
        '';
      };

      autostart = mkOption {
        type = types.bool;
        default = true;
        description = "Whether this process belongs to the default s6-rc bundle.";
      };

      dependencies = mkOption {
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                user = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "User tree that owns the dependency; null selects this tree.";
                };

                service = mkOption {
                  type = types.str;
                  default = name;
                  description = "Sibling or dotted option path of the dependency.";
                };
              };
            }
          )
        );
        default = { };
        description = "Services that must report ready before this service starts.";
      };

      observableBy = mkOption {
        type = types.submodule {
          options = {
            users = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Users allowed to observe status and readiness without controlling the service.";
            };

            groups = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Groups allowed to observe status and readiness without controlling the service.";
            };
          };
        };
        default = { };
        description = "Provider-controlled cross-user observation policy.";
      };

      restartOnChange = mkOption {
        type = types.bool;
        default = false;
        description = "Restart when the rendered definition or selected environment changes.";
      };

      passEnvironment = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Activation environment variables copied into the private service envdir.";
      };

      notificationFd = mkOption {
        type = types.nullOr (types.ints.between 3 1023);
        default = null;
        description = ''
          Readiness notification file descriptor used by the process
          (upstream `notification-fd`). Descriptors 0-2 are the standard
          streams, so only 3 and above are accepted.
        '';
      };

      downSignal = mkOption {
        type = types.nullOr (types.strMatching "[A-Za-z0-9]+");
        default = null;
        description = ''
          Signal name or number used to stop the longrun (upstream
          `down-signal`). Null keeps the upstream default of SIGTERM.
        '';
      };

      lockFd = mkOption {
        type = types.nullOr (types.ints.between 3 1023);
        default = null;
        description = ''
          File descriptor the longrun holds open on an s6-managed lock
          (upstream `lock-fd`), preventing accidental duplicate instances.
        '';
      };

      killProcessGroup = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Send the {option}`s6.timeoutKill` SIGKILL to the whole process
          group rather than the main PID (upstream `flag-timeout-killpg`).
          Useful for interpreter-wrapped services whose children would
          otherwise survive the kill.
        '';
      };

      permanentFailure = mkOption {
        type = types.submodule {
          options = {
            onExitCodes = mkOption {
              type = types.listOf (types.ints.between 0 255);
              default = [ ];
              description = ''
                Exit codes that immediately stop automatic restart. Rendered
                as a finish script exiting 125, the upstream permanent-failure
                convention.
              '';
            };

            onRepeatedFailure = mkOption {
              type = types.nullOr (
                types.submodule {
                  options = {
                    maxFailures = mkOption {
                      type = types.ints.between 1 4095;
                      description = "Matching deaths within the window that mark the service permanently failed.";
                    };
                    windowSeconds = mkOption {
                      type = types.ints.positive;
                      description = "Length of the failure-counting window in seconds.";
                    };
                    causes = mkOption {
                      type = types.listOf types.str;
                      default = [
                        "1-255"
                        "SIGABRT"
                        "SIGBUS"
                        "SIGFPE"
                        "SIGILL"
                        "SIGSEGV"
                      ];
                      description = ''
                        Deaths that count toward the limit, in the upstream
                        s6-permafailon events grammar: exit codes, dashed code
                        ranges, or SIG-prefixed signal names. The default
                        counts nonzero exits and crash signals but not
                        externally delivered signals such as SIGKILL or
                        SIGTERM.
                      '';
                    };
                  };
                }
              );
              default = null;
              description = ''
                Mark the service permanently failed after repeated matching
                deaths in a time window. Rendered as upstream
                `max-death-tally` plus an s6-permafailon finish script.
              '';
            };
          };
        };
        default = { };
        description = "Longrun permanent-failure policy; both branches render as a finish script exiting 125.";
      };

      log = mkOption {
        type = types.submodule {
          options = {
            enable = mkOption {
              type = types.bool;
              default = true;
              description = ''
                Whether this longrun gets a paired s6-log consumer writing to
                the tree's state directory. When disabled, service output
                falls through to the outer scan process's own output.
              '';
            };

            maxFileSize = mkOption {
              type = types.ints.between 4096 268435455;
              default = 1000000;
              description = ''
                Rotation threshold in bytes (upstream `s` directive, whose
                own default is 99999).
              '';
            };

            archives = mkOption {
              type = types.ints.unsigned;
              default = 10;
              description = "Rotated log files to keep (upstream `n` directive).";
            };

            totalSize = mkOption {
              type = types.ints.unsigned;
              default = 0;
              description = "Total archived bytes to keep; 0 keeps the archive count as the only bound (upstream `S`).";
            };

            rotateSeconds = mkOption {
              type = types.ints.unsigned;
              default = 0;
              description = "Rotate on a fixed period in seconds regardless of size; 0 disables (upstream `R`).";
            };

            timestamp = mkOption {
              type = types.enum [
                "iso8601"
                "tai64n"
                "none"
              ];
              default = "iso8601";
              description = "Timestamp prepended to each line (upstream `T`, `t`, or neither).";
            };
          };
        };
        default = { };
        description = "s6-log policy for the paired logger. Ignored for oneshots, which have no logger.";
      };

      timeoutUp = mkOption {
        type = types.ints.unsigned;
        default = 30000;
        description = ''
          Milliseconds s6-rc waits for the service to start (readiness for
          notifying longruns, completion for oneshots) before the transition
          fails. Upstream `timeout-up`; 0 restores the upstream default of
          no timeout.
        '';
      };
      timeoutDown = mkOption {
        type = types.ints.unsigned;
        default = 30000;
        description = ''
          Milliseconds s6-rc waits for the service to stop before the
          transition fails. Upstream `timeout-down`; 0 restores the upstream
          default of no timeout.
        '';
      };
      timeoutKill = mkOption {
        type = types.ints.unsigned;
        default = 5000;
        description = ''
          Milliseconds after a stop request before s6-supervise escalates to
          SIGKILL. Longruns only. Upstream `timeout-kill` defaults to 0,
          never escalating; this module defaults to 5000.
        '';
      };
      timeoutFinish = mkOption {
        type = types.ints.unsigned;
        default = 5000;
        description = ''
          Milliseconds the finish script may run before it is killed.
          Longruns only. Upstream `timeout-finish`; 5000 matches the
          upstream default.
        '';
      };

    }
    # Outside the NixOS system scope every process runs as the tree owner, so
    # the execution options do not exist there; the renderer falls back to the
    # tree contract's owner identity.
    // lib.optionalAttrs (s6Scope == "system") {
      execution = {
        user = mkOption {
          type = types.str;
          default = s6TreeOwner.name;
          description = "Unix user used to execute this process.";
        };

        group = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Optional primary Unix group used to execute this process.";
        };

        homeDirectory = mkOption {
          type = types.str;
          default = s6TreeOwner.home;
          description = "HOME and working directory supplied to this process.";
        };
      };
    };

    configData = mkOption {
      type = types.lazyAttrsOf (
        types.submodule (
          { config, ... }:
          {
            config.path = lib.mkDefault "${s6StateDirectory}/configuration/${runtimeName}/${config.name}";
          }
        )
      );
    };

    services = mkOption {
      type = types.attrsOf (
        types.submoduleWith {
          class = "service";
          modules = [
            (import ./service-submodule.nix {
              optionPathPrefix = serviceOptionPath;
              inherit runtimeNamePrefix;
            })
          ];
          specialArgs = {
            inherit
              s6Scope
              s6StateDirectory
              s6TreeOwner
              ;
          };
        }
      );
      visible = false;
    };
  };

  config = {
    s6 = {
      inherit runtimeName;
      optionPath = serviceOptionPath;
    };

    assertions = [
      {
        assertion = serviceNames.validServiceComponent name;
        message = "service names must match [A-Za-z0-9_][A-Za-z0-9_-]*: ${name}";
      }
      {
        assertion = builtins.stringLength runtimeName <= 200;
        message = "generated s6 service name exceeds 200 bytes: ${runtimeName}";
      }
      {
        assertion = lib.all (
          dependency:
          (dependency.user == null || validAccountName dependency.user)
          && serviceNames.validServiceReference dependency.service
        ) (lib.attrValues config.s6.dependencies);
        message = "s6.dependencies entries require a valid optional user and service option path";
      }
      {
        assertion = lib.all validAccountName config.s6.observableBy.users;
        message = "s6.observableBy.users contains an invalid user name";
      }
      {
        assertion = lib.all validAccountName config.s6.observableBy.groups;
        message = "s6.observableBy.groups contains an invalid group name";
      }
      {
        assertion = lib.all validEnvironmentName config.s6.passEnvironment;
        message = "s6.passEnvironment contains an invalid environment variable name";
      }
      {
        assertion =
          config.s6.permanentFailure.onRepeatedFailure == null
          || (
            config.s6.permanentFailure.onRepeatedFailure.causes != [ ]
            && lib.all validPermanentFailureCause config.s6.permanentFailure.onRepeatedFailure.causes
          );
        message = "s6.permanentFailure.onRepeatedFailure.causes must be non-empty exit codes, code ranges, or SIG-prefixed signal names";
      }
      {
        assertion = !config.s6.killProcessGroup || config.s6.timeoutKill != 0;
        message = "s6.killProcessGroup requires a nonzero s6.timeoutKill";
      }
      {
        assertion = config.s6.oneshotDown == [ ] || config.s6.type == "oneshot";
        message = "s6.oneshotDown requires s6.type = \"oneshot\"";
      }
      {
        assertion =
          config.s6.type == "longrun"
          || (
            config.s6.notificationFd == null
            && config.s6.downSignal == null
            && config.s6.lockFd == null
            && !config.s6.killProcessGroup
            && config.s6.permanentFailure.onExitCodes == [ ]
            && config.s6.permanentFailure.onRepeatedFailure == null
            && config.s6.observableBy.users == [ ]
            && config.s6.observableBy.groups == [ ]
          );
        message = "oneshot services have no supervisor: s6.notificationFd, downSignal, lockFd, killProcessGroup, permanentFailure, and observableBy do not apply";
      }
      {
        assertion = lib.all (configurationEntry: validConfigurationName configurationEntry.name) (
          lib.attrValues config.configData
        );
        message = "configData names must be normalized, non-empty relative paths";
      }
      {
        assertion =
          builtins.length enabledConfigurationNames == builtins.length (lib.unique enabledConfigurationNames);
        message = "configData names must remain unique after case folding";
      }
    ]
    ++ lib.optionals (s6Scope == "system") [
      {
        assertion = validAccountName config.s6.execution.user;
        message = "s6.execution.user contains an invalid user name";
      }
      {
        assertion = config.s6.execution.group == null || validAccountName config.s6.execution.group;
        message = "s6.execution.group contains an invalid group name";
      }
    ];
  };
}
