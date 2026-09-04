# Portability

Rendering, s6-rc, apply semantics, waiters, and the tree contract are shared.

## Platform boundary

| Concern | Linux/NixOS | macOS/nix-darwin |
|---|---|---|
| Outer tree | Root systemd unit prepares the tree and drops to its owner | System LaunchDaemon prepares the tree and drops to its owner |
| Apply ordering | Oneshot ordered after tree readiness and the Nix daemon | Retrying LaunchDaemon waits for readiness because launchd has no dependency graph |
| Runtime root | `/run` | `/private/var/run` |
| Account lookup | NSS | Directory Services |
| Observation policy | POSIX ACL | macOS allow ACEs plus POSIX modes |
| Shutdown backstop | `KillMode=mixed` and unit timeout | `ExitTimeOut` with process-group cleanup |

Host managers supervise one outer tree, not individual services. System units
and LaunchDaemons work without a login; user units and LaunchAgents do not.
When the host is itself an s6 tree, as in a container, the same tree
description renders as a longrun and an apply oneshot of the parent tree
through `lib.hostAdapter.renderS6Services`, and the runner reports readiness
on a notification descriptor instead of being polled.

Tree and apply jobs resolve through `/run/current-system`. Service-only
switches keep the scan alive while the apply job's bundle/account fingerprint
triggers reconciliation.

## Darwin s6 backend

On macOS 26.5.1, skalibs' Apple-selected `iopause_select` backend makes
`s6-svscan` fail with `EINVAL` on its effectively infinite timeout. The
project rebuilds skalibs with its existing `poll(2)` backend and rebuilds
execline, s6, and s6-rc against it. This changes no s6 API and keeps s6 as the
supervisor.

Modules use this package set directly; no consumer overlay is required.

## Filesystem and path constraints

The host owns the shared user-runtime parent; each tree leaf is private and
owner-writable. Runtime locations come from the tree contract rather than
platform checks scattered through generated scripts.

Oneshots connect to `s6rc-oneshot-runner` through an AF_UNIX socket. Apply
rejects runtime paths that would exceed the conservative 100-byte limit; the
default roots are safely below Linux's 108-byte and macOS's 104-byte limits.

Runtime service names and enabled `configData` paths must remain unique after
case folding. A pair that works in a case-sensitive Nix store can collide when
copied to a commonly case-insensitive APFS volume.

## Commands and environments

Generated scripts use store paths and explicit Nixpkgs `bash` and `coreutils`.
`s6-setlock` avoids a Linux-specific `flock` dependency.

Run scripts receive explicit `HOME`, `USER`, and `PATH`. `passEnvironment`
samples named values from the apply environment. s6 envdir semantics make an
unset variable and a set-but-empty variable equivalent; this is intentional.
Host adapters should not add ambient per-service configuration.

Next: [Design decisions](./design-decisions.md).
