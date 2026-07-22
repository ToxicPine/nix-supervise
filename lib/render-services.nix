{
  lib,
  pkgs,
  producer,
  s6Package,
  s6RcPackage,
  scope,
  serviceDeclarations,
  treeContract,
  crossUserRuntimeNamePrefix ? "user-",
}:

let
  serviceNames = import ./service-names.nix { inherit lib; };
  treeContractLibrary = import ./supervision-tree-contract.nix { inherit lib; };

  collectRunnableServices =
    service:
    lib.optional (service.process.argv != [ ]) service
    ++ lib.concatMap collectRunnableServices (lib.attrValues service.services);

  processServices = lib.concatMap collectRunnableServices (lib.attrValues serviceDeclarations);
  optionPathOf = service: lib.concatStringsSep "." service.s6.optionPath;
  processServiceByOptionPath = lib.listToAttrs (
    map (service: lib.nameValuePair (optionPathOf service) service) processServices
  );

  crossUserDependencyKey =
    dependency:
    builtins.toJSON {
      inherit (dependency) service user;
    };

  crossUserWaiterName =
    dependency:
    "cross-user-${
      builtins.substring 0 40 (builtins.hashString "sha256" (crossUserDependencyKey dependency))
    }";

  providerServiceNameFor =
    dependency:
    serviceNames.serviceNameFromOptionPath crossUserRuntimeNamePrefix (
      serviceNames.optionPathFromServiceReference dependency.service
    );

  resolveSameTreeDependency =
    service: dependency:
    let
      dependencyName = dependency.service;
      parentOptionPath = lib.init service.s6.optionPath;
      siblingOptionPath = lib.concatStringsSep "." (parentOptionPath ++ [ dependencyName ]);
      requestedOptionPath = if lib.hasInfix "." dependencyName then dependencyName else siblingOptionPath;
    in
    if builtins.hasAttr requestedOptionPath processServiceByOptionPath then
      (builtins.getAttr requestedOptionPath processServiceByOptionPath).s6.runtimeName
    else if builtins.hasAttr dependencyName processServiceByOptionPath then
      (builtins.getAttr dependencyName processServiceByOptionPath).s6.runtimeName
    else
      throw "service ${optionPathOf service} depends on unknown service ${dependencyName}";

  runtimeDirectoryAssignment = treeContractLibrary.runtimeDirectoryAssignment {
    contract = treeContract;
    inherit pkgs;
  };

  servicePath = lib.makeBinPath [ pkgs.coreutils ];

  executionPrefix =
    execution:
    lib.optionalString (scope == "system") (
      # s6-setuidgid is the upstream one-word idiom, but it cannot combine a
      # named user with a different named group; only that case needs the
      # envuidgid chain.
      if execution.group == null then
        "${s6Package}/bin/s6-setuidgid ${lib.escapeShellArg execution.user} "
      else
        "${s6Package}/bin/s6-envuidgid -i ${lib.escapeShellArg execution.user} "
        + "${s6Package}/bin/s6-envuidgid -i -g ${lib.escapeShellArg execution.group} "
        + "${s6Package}/bin/s6-applyuidgid -Uz "
    );

  renderService =
    service:
    let
      serviceName = service.s6.runtimeName;
      isOneshot = service.s6.type == "oneshot";
      logPolicy = service.s6.log;
      loggerEnabled = !isOneshot && logPolicy.enable;
      loggerName = "${serviceName}-log";
      # Outside the system scope the execution options do not exist and every
      # process runs as the tree owner.
      execution =
        service.s6.execution or {
          user = treeContract.owner.name;
          group = null;
          homeDirectory = treeContract.owner.home;
        };
      command = map toString service.process.argv;
      downCommand = map toString service.s6.oneshotDown;
      declaredDependencies = lib.mapAttrsToList (_alias: dependency: {
        user = if dependency.user == null then treeContract.owner.name else dependency.user;
        inherit (dependency) service;
      }) service.s6.dependencies;
      dependencyReferences = {
        sameTree = lib.filter (dependency: dependency.user == treeContract.owner.name) declaredDependencies;
        crossUser = lib.unique (
          lib.filter (dependency: dependency.user != treeContract.owner.name) declaredDependencies
        );
      };
      compiledDependencies = lib.unique (
        map (resolveSameTreeDependency service) dependencyReferences.sameTree
        ++ map crossUserWaiterName dependencyReferences.crossUser
      );
      enabledConfiguration = lib.filterAttrs (_: value: value.enable) service.configData;
      configurationDirectory = pkgs.linkFarm "nix-supervise-config-${serviceName}" (
        lib.mapAttrsToList (name: value: {
          inherit name;
          path = value.source;
        }) enabledConfiguration
      );
      definition = {
        inherit command compiledDependencies downCommand;
        configData = lib.mapAttrs (_: value: toString value.source) enabledConfiguration;
        s6 = {
          inherit (service.s6)
            autostart
            downSignal
            killProcessGroup
            lockFd
            notificationFd
            passEnvironment
            permanentFailure
            restartOnChange
            timeoutDown
            timeoutFinish
            timeoutKill
            timeoutUp
            type
            ;
          inherit (execution) group homeDirectory user;
        };
      };
      definitionHash = builtins.hashString "sha256" (builtins.toJSON definition);
      makeCommandScript =
        scriptKind: argv:
        pkgs.writeShellScript "nix-supervise-${scriptKind}-${serviceName}" ''
          exec 2>&1
          cd ${lib.escapeShellArg execution.homeDirectory} || exit 111
          ${runtimeDirectoryAssignment}
          exec ${s6Package}/bin/s6-envdir -I "$tree_runtime_directory/environment/${serviceName}" \
            ${pkgs.coreutils}/bin/env \
              HOME=${lib.escapeShellArg execution.homeDirectory} \
              USER=${lib.escapeShellArg execution.user} \
              PATH=${lib.escapeShellArg servicePath} \
            ${executionPrefix execution}${lib.escapeShellArgs argv}
        '';
      runScript = makeCommandScript "run" command;
      downScript = if downCommand == [ ] then null else makeCommandScript "down" downCommand;
      loggerDirectives = [
        "n${toString logPolicy.archives}"
        "s${toString logPolicy.maxFileSize}"
      ]
      ++ lib.optional (logPolicy.totalSize != 0) "S${toString logPolicy.totalSize}"
      ++ lib.optional (logPolicy.rotateSeconds != 0) "R${toString logPolicy.rotateSeconds}"
      ++ lib.optional (logPolicy.timestamp == "iso8601") "T"
      ++ lib.optional (logPolicy.timestamp == "tai64n") "t";
      loggerRunScript = pkgs.writeShellScript "nix-supervise-log-${serviceName}" ''
        exec ${s6Package}/bin/s6-log -d 3 -- ${lib.concatStringsSep " " loggerDirectives} ${lib.escapeShellArg "${treeContract.stateDirectory}/logs/${serviceName}"}
      '';
      permanentFailure = service.s6.permanentFailure;
      finishNeeded =
        !isOneshot && (permanentFailure.onExitCodes != [ ] || permanentFailure.onRepeatedFailure != null);
      finishScript = pkgs.writeShellScript "nix-supervise-finish-${serviceName}" (
        lib.optionalString (permanentFailure.onExitCodes != [ ]) ''
          case "$1" in
            ${lib.concatMapStringsSep "|" toString permanentFailure.onExitCodes}) exit 125 ;;
          esac
        ''
        + lib.optionalString (permanentFailure.onRepeatedFailure != null) ''
          exec ${s6Package}/bin/s6-permafailon \
            ${toString permanentFailure.onRepeatedFailure.windowSeconds} \
            ${toString permanentFailure.onRepeatedFailure.maxFailures} \
            ${lib.escapeShellArg (lib.concatStringsSep "," permanentFailure.onRepeatedFailure.causes)} \
            ${pkgs.coreutils}/bin/true
        ''
        + "exit 0\n"
      );
    in
    {
      inherit
        compiledDependencies
        configurationDirectory
        definitionHash
        dependencyReferences
        downScript
        finishNeeded
        finishScript
        isOneshot
        loggerEnabled
        loggerName
        loggerRunScript
        runScript
        serviceName
        ;
      declaration = service;
      optionPath = optionPathOf service;
    };

  renderedServices = map renderService processServices;

  crossUserDependencyReferences = lib.unique (
    lib.concatMap (renderedService: renderedService.dependencyReferences.crossUser) renderedServices
  );

  renderCrossUserWaiter =
    dependency:
    let
      serviceName = crossUserWaiterName dependency;
      providerServiceName = providerServiceNameFor dependency;
      reference = "${dependency.user}/${dependency.service}";
      runScript = pkgs.writeShellScript "nix-supervise-wait-${serviceName}" ''
        exec 2>&1

        reported_unavailable=0
        while true; do
          provider_uid="$(${pkgs.coreutils}/bin/id -u -- ${lib.escapeShellArg dependency.user} 2>/dev/null || true)"
          if [[ -n "$provider_uid" ]]; then
            provider_service_dir=${lib.escapeShellArg treeContract.userRuntimeRoot}/$provider_uid/live/servicedirs/${lib.escapeShellArg providerServiceName}
            if [[ -d "$provider_service_dir" ]]; then
              wait_state=-u
              [[ ! -f "$provider_service_dir/notification-fd" ]] || wait_state=-U
              if ${s6Package}/bin/s6-svwait "$wait_state" "$provider_service_dir" 2>/dev/null; then
                printf '\n' >&3
                exec ${s6Package}/bin/s6-svwait -d "$provider_service_dir"
              fi
            fi
          fi

          if ((reported_unavailable == 0)); then
            printf '%s\n' ${lib.escapeShellArg "cross-user dependency ${reference} is unavailable"} >&2
            reported_unavailable=1
          fi
          ${pkgs.coreutils}/bin/sleep 1
        done
      '';
    in
    {
      inherit
        dependency
        providerServiceName
        runScript
        serviceName
        ;
      consumers = map (renderedService: renderedService.serviceName) (
        lib.filter (
          renderedService:
          lib.any (
            candidate: crossUserDependencyKey candidate == crossUserDependencyKey dependency
          ) renderedService.dependencyReferences.crossUser
        ) renderedServices
      );
    };

  crossUserWaiters = map renderCrossUserWaiter crossUserDependencyReferences;

  allRuntimeNames =
    lib.concatMap (
      service: [ service.serviceName ] ++ lib.optional service.loggerEnabled service.loggerName
    ) renderedServices
    ++ map (waiter: waiter.serviceName) crossUserWaiters;
  foldedRuntimeNames = map lib.toLower allRuntimeNames;
  runtimeNamesArePortable =
    builtins.length foldedRuntimeNames == builtins.length (lib.unique foldedRuntimeNames);

  writeOneshotSourceDefinition =
    renderedService:
    let
      s6Policy = renderedService.declaration.s6;
    in
    ''
      service_directory="$out/${renderedService.serviceName}"
      mkdir -p "$service_directory/dependencies.d"
      chmod 0700 "$service_directory"
      printf 'oneshot\n' > "$service_directory/type"
      printf '%s\n' ${renderedService.runScript} > "$service_directory/up"
      ${lib.optionalString (renderedService.downScript != null) ''
        printf '%s\n' ${renderedService.downScript} > "$service_directory/down"
      ''}
      printf '%s\n' ${toString s6Policy.timeoutUp} > "$service_directory/timeout-up"
      printf '%s\n' ${toString s6Policy.timeoutDown} > "$service_directory/timeout-down"
      ${lib.concatMapStringsSep "\n" (dependency: ''
        touch "$service_directory/dependencies.d/${dependency}"
      '') renderedService.compiledDependencies}
    '';

  writeLongrunSourceDefinition =
    renderedService:
    let
      s6Policy = renderedService.declaration.s6;
      repeatedFailure = s6Policy.permanentFailure.onRepeatedFailure;
    in
    ''
      service_directory="$out/${renderedService.serviceName}"
      mkdir -p "$service_directory/dependencies.d" "$service_directory/data"
      chmod 0700 "$service_directory"
      printf 'longrun\n' > "$service_directory/type"
      cp ${renderedService.runScript} "$service_directory/run"
      printf '%s\n' ${lib.escapeShellArg renderedService.definitionHash} > "$service_directory/data/definition-hash"
      printf '%s\n' ${toString s6Policy.timeoutUp} > "$service_directory/timeout-up"
      printf '%s\n' ${toString s6Policy.timeoutDown} > "$service_directory/timeout-down"
      printf '%s\n' ${toString s6Policy.timeoutKill} > "$service_directory/timeout-kill"
      printf '%s\n' ${toString s6Policy.timeoutFinish} > "$service_directory/timeout-finish"
      ${lib.optionalString (s6Policy.downSignal != null) ''
        printf '%s\n' ${lib.escapeShellArg s6Policy.downSignal} > "$service_directory/down-signal"
      ''}
      ${lib.optionalString (s6Policy.lockFd != null) ''
        printf '%s\n' ${toString s6Policy.lockFd} > "$service_directory/lock-fd"
      ''}
      ${lib.optionalString s6Policy.killProcessGroup ''
        touch "$service_directory/flag-timeout-killpg"
      ''}
      ${lib.optionalString (repeatedFailure != null) ''
        # One extra tally slot so the triggering death cannot age out of the
        # tally before s6-permafailon counts it; upstream caps the tally at
        # 4096.
        printf '%s\n' ${
          toString (lib.min 4096 (repeatedFailure.maxFailures + 1))
        } > "$service_directory/max-death-tally"
      ''}
      ${lib.optionalString (s6Policy.notificationFd != null) ''
        printf '%s\n' ${toString s6Policy.notificationFd} > "$service_directory/notification-fd"
      ''}
      ${lib.optionalString renderedService.finishNeeded ''
        cp ${renderedService.finishScript} "$service_directory/finish"
      ''}
      ${lib.concatMapStringsSep "\n"
        (dependency: ''
          touch "$service_directory/dependencies.d/${dependency}"
        '')
        (
          renderedService.compiledDependencies
          ++ lib.optional renderedService.loggerEnabled renderedService.loggerName
        )
      }
      ${lib.optionalString renderedService.loggerEnabled ''
        printf '%s\n' ${lib.escapeShellArg renderedService.loggerName} > "$service_directory/producer-for"
        logger_directory="$out/${renderedService.loggerName}"
        mkdir -p "$logger_directory"
        chmod 0700 "$logger_directory"
        printf 'longrun\n' > "$logger_directory/type"
        cp ${renderedService.loggerRunScript} "$logger_directory/run"
        printf '3\n' > "$logger_directory/notification-fd"
        printf '%s\n' ${lib.escapeShellArg renderedService.serviceName} > "$logger_directory/consumer-for"
      ''}
    '';

  writeServiceSourceDefinition =
    renderedService:
    if renderedService.isOneshot then
      writeOneshotSourceDefinition renderedService
    else
      writeLongrunSourceDefinition renderedService;

  writeCrossUserWaiterSourceDefinition = waiter: ''
    service_directory="$out/${waiter.serviceName}"
    mkdir -p "$service_directory"
    chmod 0700 "$service_directory"
    printf 'longrun\n' > "$service_directory/type"
    cp ${waiter.runScript} "$service_directory/run"
    printf '3\n' > "$service_directory/notification-fd"
    printf '30000\n' > "$service_directory/timeout-up"
  '';

  sourceDefinitions =
    assert lib.assertMsg runtimeNamesArePortable
      "generated s6 runtime names collide after case folding";
    pkgs.runCommand "nix-supervise-source-definitions" { } ''
      mkdir -p "$out/default/contents.d"
      printf 'bundle\n' > "$out/default/type"
      ${lib.concatMapStringsSep "\n" writeServiceSourceDefinition renderedServices}
      ${lib.concatMapStringsSep "\n" writeCrossUserWaiterSourceDefinition crossUserWaiters}
      ${lib.concatMapStringsSep "\n" (
        renderedService:
        lib.optionalString renderedService.declaration.s6.autostart (
          ''
            touch "$out/default/contents.d/${renderedService.serviceName}"
          ''
          + lib.optionalString renderedService.loggerEnabled ''
            touch "$out/default/contents.d/${renderedService.loggerName}"
          ''
        )
      ) renderedServices}
    '';

  compiledDatabase =
    pkgs.runCommand "nix-supervise-compiled-database" { nativeBuildInputs = [ s6RcPackage ]; }
      ''
        s6-rc-compile "$out" ${sourceDefinitions}
        s6-rc-db -c "$out" check
      '';

  configurationTree = pkgs.linkFarm "nix-supervise-configuration-tree" (
    map (renderedService: {
      name = renderedService.serviceName;
      path = renderedService.configurationDirectory;
    }) renderedServices
  );

  manifest = {
    schemaVersion = 4;
    compiledDatabase = toString compiledDatabase;
    inherit producer;
    tree = {
      inherit scope;
      inherit (treeContract) name;
      owner = treeContract.owner.name;
    };
    crossUserDependencies = map (waiter: {
      inherit (waiter) consumers providerServiceName serviceName;
      inherit (waiter.dependency) service user;
    }) crossUserWaiters;
    services = lib.listToAttrs (
      map (
        renderedService:
        lib.nameValuePair renderedService.serviceName {
          inherit (renderedService) definitionHash optionPath;
          dependencies = renderedService.compiledDependencies;
          crossUserDependencies = map (dependency: {
            inherit (dependency) service user;
            providerServiceName = providerServiceNameFor dependency;
            waiter = crossUserWaiterName dependency;
          }) renderedService.dependencyReferences.crossUser;
          inherit (renderedService.declaration.s6)
            autostart
            observableBy
            passEnvironment
            restartOnChange
            type
            ;
        }
      ) renderedServices
    );
  };

  manifestJson = pkgs.writeText "nix-supervise-manifest.json" (builtins.toJSON manifest);

  serviceBundle = pkgs.runCommand "nix-supervise-service-bundle" { } ''
    mkdir -p "$out"
    ln -s ${compiledDatabase} "$out/compiled-database"
    ln -s ${configurationTree} "$out/configuration"
    cp ${manifestJson} "$out/manifest.json"
  '';
in
{
  inherit
    compiledDatabase
    manifest
    serviceBundle
    sourceDefinitions
    ;
}
