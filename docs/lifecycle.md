# Lifecycle and failure model

## First initialization

Under a per-tree `s6-setlock` lock, apply:

1. Validate the immutable bundle and probe the already-running scan.
2. Create an indirect root for the bundle and a writable, private copy of the
   compiled s6-rc database.
3. Stage a new environment snapshot and configuration link.
4. Run `s6-rc-init`; it creates the live database and starts supervisors with
   services still down.
5. Reconcile exact observation ACLs after supervisor paths exist.
6. Transition to the pruned `default` bundle.
7. Record the live database and each step's outcome in the runtime manifest.

ACLs precede the target transition, so a service is not advertised as
observable before its access policy exists.

## Online update

For a live tree, apply dry-runs and performs `s6-rc-update`. s6-rc preserves
unaffected supervisors and child PIDs. A conversion file requests restarts
only when `restartOnChange` detects a definition or environment change.

It then reconciles ACLs and prunes to `default`; omitted services do not remain
as out-of-band intent.

## Commit boundary

Before the live database changes, failure rolls back staged configuration,
environment, and a newly created bundle root.

Once `s6-rc-init` or `s6-rc-update` makes the database live, that database is a
committed runtime fact even if ACL reconciliation or the target transition
later fails. Apply then:

- records the actual database and failed phase;
- retains the inputs needed by any process that may already use them;
- returns nonzero;
- relies on a same-generation retry to converge.

The manifest distinguishes database, ACL, and target success because reporting
the old database as live would make cleanup and retries unsafe.

## Runtime epochs and GC roots

PID-preserving updates can leave old processes using previous Nix closures, so
every applied bundle remains rooted for the runtime epoch. A new epoch clears
those roots, the live database, and other boot-scoped state.

Linux combines kernel boot identity with PID namespace identity so a restarted
container on the same host is a new epoch. Darwin uses `kern.boottime`. A
container entrypoint may supply `NIX_SUPERVISE_RUNTIME_EPOCH` when neither
source represents its lifecycle correctly. An ordinary crash restart within
one epoch must not erase a potentially live tree.

## Concurrency

Applies serialize within a tree; independent trees apply concurrently.
Waiters, not a global lock or host ordering, handle cross-tree readiness.

## Shutdown

The tree runner diverts SIGTERM into an all-down s6-rc transition with a global
timeout, waits for reverse dependency shutdown, then asks the scan to exit.
Per-service down, kill, and finish timeouts still apply inside that global
window. systemd or launchd supplies a slightly longer hard deadline in case
the cooperative shutdown fails.

Next: [Cross-user observation](./cross-user-observation.md).
