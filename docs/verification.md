# Verification

## `nix flake check`

Cross-platform checks cover:

- package and Home Manager bundle builds;
- schema rejection and deterministic manifest/graph evaluation;
- Nix source formatting and shellcheck without suppressed findings;
- ACL reconciler unit tests for validation, policy ordering, exact ACLs, and
  symlink/path safety;
- tree-runner validation, readiness notification, and an end-to-end s6/s6-rc
  lifecycle;
- standalone system-scope evaluation and the s6-rc host adapter rendering.

Linux additionally evaluates NixOS modules and runs a `microvm.nix` guest that
exercises real cross-account ACL behavior. Linux hosts use QEMU. Supported
macOS hosts run the same Linux guest with vfkit through Apple's
Virtualization.framework. Darwin also evaluates launchd wiring and starts and
stops a sandboxed native-Darwin s6 tree with the patched stack.

The MicroVM is a flake-only check. Non-flake imports do not pin or expose the
test-only `microvm.nix` dependency.

The Linux `s6-host-adapter-lifecycle` check runs a root-owned parent and child
tree in a disposable `vmTools` Linux guest. It checks activation ordering,
failed activation and recovery, apply-only updates preserving PIDs,
runtime-directory changes, child removal, ordered parent shutdown, and release of a stalled empty scan
after process-group escalation. A private Nix database lets the apply program
create GC roots without recursive Nix. This tests same-owner tree composition;
cross-account privilege enforcement belongs to the MicroVM test. It does not
test forced teardown of arbitrary daemons that create separate sessions.

The Linux guest cannot exercise launchd, macOS ACLs, or Darwin binaries. The
native checks and focused unit tests therefore cover distinct paths rather
than duplicate the MicroVM lifecycle test.

## Host-independent lifecycle test

The flake's `lifecycle` check supplies a fresh outer tree without systemd or
launchd. `bash tests/run-lifecycle.sh` runs the same scenario directly. It
checks:

- invalid bundle and runtime-state rejection, scan readiness, and recovery
  from a failed startup target;
- first initialization, environment/configuration propagation, and logging;
- online graph update, explicit restart, and unaffected PID preservation;
- non-autostart services, exact pruning, oneshot teardown, runtime-epoch
  cleanup, and reconstruction.

## Cross-user acceptance

The Linux MicroVM proves:

- a provider can authorize a named observer;
- the observer can wait for readiness and read status;
- unrelated services remain private;
- the observer cannot control the provider;
- simultaneous subscribers remain isolated;
- policy removal eventually revokes access.

## Deliberate limits

Repository tests do not load services into the developer's systemd or launchd,
alter host accounts, or mutate host ACLs. Real launchd delivery of SIGTERM,
cross-account Directory Services behavior, and end-to-end privileged Darwin
ACL enforcement require an explicitly disposable machine.

Document a guarantee here only when a listed test exercises it; otherwise name
the required external environment.
