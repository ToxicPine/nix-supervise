{
  home-manager,
  microvm,
  nixpkgs,

  pkgs,
  self,
}:

let
  hostPkgs = pkgs;
  hostSystem = hostPkgs.stdenv.hostPlatform.system;
  hostIsDarwin = hostPkgs.stdenv.hostPlatform.isDarwin;
  guestSystem =
    if hostIsDarwin then nixpkgs.lib.replaceString "-darwin" "-linux" hostSystem else hostSystem;
  guestPkgs = import nixpkgs { system = guestSystem; };
  s6Package = self.packages.${guestSystem}.s6;
  readySleep = guestPkgs.writeShellScript "nix-supervise-ready-sleep" ''
    printf '\n' >&3
    exec ${guestPkgs.coreutils}/bin/sleep infinity
  '';
  homeManagerBootProbe = guestPkgs.writeShellScript "nix-supervise-home-manager-boot-probe" ''
    test "''${BOOT_PROBE_TOKEN:-}" = "boot-value"
    printf '\n' >&3
    exec ${guestPkgs.coreutils}/bin/sleep infinity
  '';
  providerPrivateSystem = nixpkgs.lib.nixosSystem {
    system = guestSystem;
    modules = [
      self.nixosModules.default
      {
        system.stateVersion = "26.05";
        boot.loader.grub.enable = false;
        fileSystems."/" = {
          device = "none";
          fsType = "ext4";
        };
        users.users.provider.isNormalUser = true;
        supervision.users.provider.services.database = {
          process.argv = [ readySleep ];
          s6.notificationFd = 3;
        };
      }
    ];
  };
  providerPrivateApply = providerPrivateSystem.config.supervision.userApplyPackages.provider;

  nixosGuest = nixpkgs.lib.nixosSystem {
    system = guestSystem;
    modules = [
      microvm.nixosModules.microvm
      self.nixosModules.default
      home-manager.nixosModules.home-manager
      self.nixosModules.homeManagerServices
      (
        { pkgs, ... }:
        {
          system.stateVersion = "26.05";
          boot.initrd.systemd.enable = true;
          networking = {
            hostName = "nix-supervise-test";
            useDHCP = false;
          };

          microvm = {
            hypervisor = if hostIsDarwin then "vfkit" else "qemu";
            mem = 1024;
            vmHostPackages = hostPkgs;
            volumes = [
              {
                image = "output.img";
                label = "output";
                mountPoint = "/output";
                size = 32;
              }
            ];
          };

          users = {
            users = {
              observer.isNormalUser = true;
              consumer.isNormalUser = true;
              home_manager.isNormalUser = true;
              provider.isNormalUser = true;
              worker = {
                isSystemUser = true;
                group = "worker";
              };
            };
            groups.worker = { };
          };

          home-manager = {
            useGlobalPkgs = true;
            users.home_manager = {
              home.stateVersion = "26.05";
              supervision.services.boot-probe = {
                process.argv = [ homeManagerBootProbe ];
                s6 = {
                  notificationFd = 3;
                  passEnvironment = [ "BOOT_PROBE_TOKEN" ];
                };
              };
            };
          };

          services.nix-supervise.homeManager.users.home_manager.applyEnvironment.BOOT_PROBE_TOKEN =
            "boot-value";

          supervision.system.services = {
            provider = {
              process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
              s6.observableBy.users = [ "observer" ];
            };

            private = {
              process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
              s6.execution = {
                user = "worker";
                group = "worker";
                homeDirectory = "/var/empty";
              };
            };
          };

          supervision.users = {
            consumer.services.client = {
              process.argv = [
                "${pkgs.coreutils}/bin/sleep"
                "infinity"
              ];
              s6.dependencies.database = {
                user = "provider";
                service = "database";
              };
            };

            provider.services.database = {
              process.argv = [ readySleep ];
              s6 = {
                notificationFd = 3;
                observableBy.users = [
                  "consumer"
                  "observer"
                ];
              };
            };
          };

          systemd.services.nix-supervise-microvm-test = {
            description = "nix-supervise isolated lifecycle test";
            wantedBy = [ "multi-user.target" ];
            requires = [
              "nix-supervise-apply-system.service"
              "nix-supervise-apply-provider.service"
              "nix-supervise-apply-consumer.service"
              "nix-supervise-apply-home_manager.service"
            ];
            after = [
              "nix-supervise-apply-system.service"
              "nix-supervise-apply-provider.service"
              "nix-supervise-apply-consumer.service"
              "nix-supervise-apply-home_manager.service"
            ];
            path = [
              pkgs.coreutils
              pkgs.findutils
              pkgs.procps
              pkgs.systemd
              pkgs.util-linux
              s6Package
            ];
            serviceConfig.Type = "oneshot";
            script = ''
              set -eu

              finish() {
                status=$?
                trap - EXIT
                if (( status == 0 )); then
                  touch /output/passed
                else
                  printf 'guest test failed with status %s\n' "$status" > /output/failed
                fi
                sync
                systemctl reboot
                exit "$status"
              }
              trap finish EXIT

              as_user() {
                user=$1
                shift
                runuser -u "$user" -- "$@"
              }

              expect_failure() {
                if "$@"; then
                  return 1
                fi
              }

              provider=/run/nix-supervise/system/live/servicedirs/system-8-provider
              private=/run/nix-supervise/system/live/servicedirs/system-7-private
              s6-svwait -u "$provider"
              s6-svwait -u "$private"

              as_user observer s6-svstat "$provider"
              as_user observer s6-svwait -u "$provider"
              expect_failure as_user observer s6-svc -d "$provider"
              expect_failure as_user observer s6-svstat "$private"

              private_pid=$(s6-svstat -o pid "$private")
              test "$(ps -o user= -p "$private_pid" | xargs)" = worker

              provider_uid=$(id -u provider)
              consumer_uid=$(id -u consumer)
              user_provider=/run/nix-supervise/users/$provider_uid/live/servicedirs/user-8-database
              user_consumer=/run/nix-supervise/users/$consumer_uid/live/servicedirs/user-6-client
              as_user provider s6-svwait -u "$user_provider"
              as_user consumer s6-svwait -u "$user_consumer"
              as_user consumer s6-svstat "$user_provider"
              expect_failure as_user consumer s6-svc -d "$user_provider"

              home_manager_uid=$(id -u home_manager)
              home_manager_service_directory=/run/nix-supervise/users/$home_manager_uid/live/servicedirs/user-10-boot-probe
              as_user home_manager s6-svwait -U "$home_manager_service_directory"
              systemctl is-active --quiet nix-supervise-apply-home_manager.service

              provider_event=$user_provider/event
              as_user consumer s6-svlisten1 -t 30000 -d "$user_provider" true \
                >/tmp/nix-supervise-listener.log 2>&1 &
              listener_pid=$!
              subscriber_fifo=""
              for _attempt in $(seq 1 200); do
                subscriber_fifo=$(find "$provider_event" -mindepth 1 -maxdepth 1 -type p -print -quit)
                test -n "$subscriber_fifo" && break
                sleep 0.05
              done
              test -n "$subscriber_fifo"
              expect_failure as_user observer rm "$subscriber_fifo"
              kill "$listener_pid" || true
              wait "$listener_pid" || true

              provider_tree_pid=$(systemctl show -p MainPID --value nix-supervise-tree-provider.service)
              provider_service_pid=$(as_user provider s6-svstat -o pid "$user_provider")

              as_user provider ${providerPrivateApply}/bin/nix-supervise-user-provider-apply-current
              expect_failure as_user consumer s6-svstat "$user_provider"
              /run/current-system/sw/bin/nix-supervise-tree-apply-as \
                provider \
                /run/nix-supervise/users/$provider_uid \
                /run/current-system/sw/bin/nix-supervise-user-provider-apply-current
              as_user consumer s6-svstat "$user_provider"
              test "$(systemctl show -p MainPID --value nix-supervise-tree-provider.service)" = \
                "$provider_tree_pid"
              test "$(as_user provider s6-svstat -o pid "$user_provider")" = \
                "$provider_service_pid"
            '';
          };
        }
      )
    ];
  };
in
hostPkgs.runCommandLocal "nix-supervise-microvm"
  {
    nativeBuildInputs = [
      nixosGuest.config.microvm.declaredRunner
      hostPkgs.p7zip
    ];
    requiredSystemFeatures = nixpkgs.lib.optional hostIsDarwin "apple-virt";
    meta.timeout = 300;
  }
  ''
    microvm-run
    7z e output.img passed failed || true
    if [[ -e failed ]]; then
      cat failed >&2
      exit 1
    fi
    test -e passed
    mkdir "$out"
    cp passed "$out/"
  ''
