# nix-supervise

![Project Status: alpha](https://img.shields.io/badge/status-alpha-orange)

> [!WARNING]
> This project is experimental and alpha-quality. Expect breaking changes to
> module options and runtime contracts.

Unified declarative service supervision that runs on Linux, macOS, and inside
containers, powered by s6/s6-rc.

In a `nix-supervise` configuration, you declare programs that should run
continuously as services. s6 is the process supervisor: it starts each program,
monitors its process, and starts it again if it exits while the service should
be up.

`nix-supervise` renders [Nixpkgs modular service](https://nixos.org/manual/nixos/unstable/#modular-services)
declarations for s6/s6-rc. Nix defines the processes and their dependencies;
s6 supervises them, while s6-rc handles readiness-aware startup, updates, and
shutdown.

## When nix-supervise fits

`nix-supervise` is a good fit when you:

- build a `dockerTools` or `oci2nix` container that needs to supervise several
  processes without bringing in systemd;
- want the same service declarations and supervisor behavior on Linux and
  macOS;
- want a Home Manager generation to own a service set without coupling it to
  the host's init system; or
- need user services to start at boot without waiting for a login session.

`nix-supervise` began as the supervision layer for a mutable Nix-based OS in a
Docker container: Home Manager managed its generations, so it needed to apply
their services without depending on systemd.

A single-process container does not need `nix-supervise`. If each service should
be represented by a native systemd unit or LaunchDaemon, use the host's native
service model instead.

For a Nix-based operating system with s6 as its init system, see
[sixos](https://codeberg.org/amjoseph/sixos). `nix-supervise` is a portable
supervision layer rather than an operating system.

## Quick start

Add this repository to your flake inputs as `nix-supervise`, then choose the
integration that owns the service set.

### NixOS host-managed user and system services

```nix
{
  inputs,
  pkgs,
  ...
}:
{
  imports = [ inputs.nix-supervise.nixosModules.default ];

  users.users.alice = {
    isNormalUser = true;
    createHome = true;
  };

  supervision.users.alice.services.web = {
    process.argv = [
      "${pkgs.python3}/bin/python3"
      "-m"
      "http.server"
      "8080"
    ];
    s6.restartOnChange = true;
  };
}
```

After `nixos-rebuild switch`, `web` starts at boot as Alice, uses her home as
its working directory, and logs through `s6-log`. It does not require a login
session or Home Manager profile.

For system services, use `supervision.system.services`; each process may select
an execution user with `s6.execution`.

### nix-darwin host-managed user services

```nix
{
  inputs,
  pkgs,
  ...
}:
{
  imports = [ inputs.nix-supervise.darwinModules.default ];

  users.users.alice = {
    home = "/Users/alice";
    uid = 501;
  };

  supervision.users.alice.services.web.process.argv = [
    "${pkgs.python3}/bin/python3"
    "-m"
    "http.server"
    "8080"
  ];
}
```

After `darwin-rebuild switch`, the service starts at boot as Alice without
requiring a GUI login.

### Home Manager embedded in NixOS or nix-darwin

When Home Manager is part of the host configuration, import the composed
host integration and enable boot restoration for each supervised user:

```nix
{
  inputs,
  pkgs,
  ...
}:
{
  imports = [
    inputs.home-manager.nixosModules.home-manager
    inputs.nix-supervise.nixosModules.homeManagerServices
  ];

  home-manager.useGlobalPkgs = true;
  home-manager.users.alice = {
    home.stateVersion = "26.05";
    supervision.services.web.process.argv = [
      "${pkgs.python3}/bin/python3"
      "-m"
      "http.server"
      "8080"
    ];
  };

  services.nix-supervise.homeManager.users.alice.enable = true;
}
```

Use Home Manager's nix-darwin module and
`darwinModules.homeManagerServices` on macOS. The host integration starts the
tree and applies the selected Home Manager services at boot. It derives the
user, home, runtime path, command, and update trigger from the Home Manager
configuration. Set
`services.nix-supervise.homeManager.users.<name>.applyEnvironment` when a
service's `s6.passEnvironment` values are also needed at boot.

### Standalone Home Manager with a host adapter

Import `homeManagerModules.default` in the home
configuration and `nixosModules.hostAdapter` or `darwinModules.hostAdapter` in
the host configuration. Declare
`services.nix-supervise.hostAdapter.trees.<user>.owner`, then activate Home
Manager after the host tree starts. Standalone services must be reapplied after
a reboot.

### Home Manager services in a Linux container

Add `packages.${system}.treeRunner` to a Linux container, then start the
supervisor and apply the active Home Manager services from its entrypoint:

```sh
nix-supervise-tree-run user "$USER" /run/nix-supervise/users &
nix-supervise-apply-current
```

`nix-supervise-tree-run -n FD` writes one newline to descriptor `FD` when the
scan answers, the s6 readiness convention, so a supervising s6 service can
declare `notification-fd` instead of polling. You can replace
`nix-supervise-tree-run` with another compatible s6 scan manager.

### A root service generation for an s6 container

A container can compile its root service generation without evaluating NixOS.
`lib.evalSystemServices` evaluates the portable system-services module and
checks its assertions:

```nix
let
  evaluation = nix-supervise.lib.evalSystemServices {
    inherit pkgs;
    modules = [
      {
        supervision.system.stateDirectory = "/data/supervision";
        supervision.system.services.web.process.argv = [ "${pkgs.python3}/bin/python3" "-m" "http.server" ];
      }
    ];
  };
in
evaluation.config.supervision.system.applyPackage
```

The apply package populates a root-owned fixed tree at
`supervision.system.tree.runtimeDirectory` once the host has started it with
`nix-supervise-tree-run fixed root <directory>`. To supervise further trees
from that one, `lib.hostAdapter.renderS6Services` renders a host-adapter tree
description as two services of the parent tree: a longrun for the runner,
ready when its scan answers, and a oneshot that runs the generation-bound
apply command. It is the s6 counterpart of the systemd and launchd adapters.
On parent-generation updates, a changed apply command, environment, or
`applyTriggers` reruns that oneshot without restarting the child scan.
Changes to the runner itself, including its runtime location, restart the
runner and reapply the child generation.

The container supplies accounts, home directories (including `/var/empty`
for the default root service working directory), boot-time generation
selection, and Home Manager activation policy. It can make the child runner
depend on home provisioning and its apply oneshot depend on a ready Nix
daemon. These helpers compile and connect the services; the container still
owns its init and shutdown integration.

Do not declare the same user's services in both Home Manager and the host
configuration. Either one must own that user's complete service set.

## Declaring services and supervision policy

Each service declares its command under `process.argv` and its supervision
policy under `s6`:

```nix
supervision.services = {
  prepare = {
    process.argv = [ "${pkgs.my-app}/bin/my-app-migrate" ];
    s6.type = "oneshot";
  };

  api = {
    process.argv = [ "${pkgs.my-app}/bin/my-app" ];
    s6 = {
      dependencies.prepare = { };
      notificationFd = 3;
      passEnvironment = [ "API_TOKEN" ];
      restartOnChange = true;
      permanentFailure.onRepeatedFailure = {
        maxFailures = 5;
        windowSeconds = 60;
      };
    };
  };
};
```

This extends Nixpkgs' modular-services schema with s6 policy. Longruns are
supervised and logged; oneshots run during service transitions. The shared
options also cover nested services, `configData`, log rotation, stop behavior,
and timeouts.

### Cross-user readiness dependencies and observation

A consumer can wait for a longrun in another user tree:

```nix
supervision.services.api.s6.dependencies.database = {
  user = "provider";
  service = "database";
};
```

The provider independently authorizes observation:

```nix
supervision.services.database.s6.observableBy.users = [ "consumer" ];
```

The consumer waits for provider readiness but can neither control that service
nor inspect unrelated services. See
[Cross-user observation](./docs/cross-user-observation.md) for details.

## Platform compatibility

Supported systems are `aarch64-darwin`, `aarch64-linux`, and `x86_64-linux`.
The flake currently pins Nixpkgs, Home Manager, and nix-darwin 26.05.
Cross-user observation requires an ACL-capable runtime filesystem. See
[Portability](./docs/portability.md) for platform-specific constraints.

## Design documentation

The [design documentation](./docs/README.md) covers architecture, lifecycle,
cross-user observation, portability, decisions, and verification. WARNING: it's written by LLMs.
