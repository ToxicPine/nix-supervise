# Design decisions

## Nixpkgs modular-service findings

The schema is constructed with `lib.services.configure`; portable Nixpkgs
types remain authoritative for `process.argv`, `configData`, and nested
`services`.

- `extraRootModules` affect only top-level services, so the s6 module must
  explicitly extend nested `services` with itself.
- Assertions and warnings must be collected with the containing option's
  location, matching Nixpkgs' own integrations.
- An ownership-only parent exposes `process.argv = [ ]`; checking only for the
  attribute creates a phantom empty-command service. Rendering therefore
  requires a non-empty argument vector while still traversing children.
- Nested services express ownership and naming structure, not implicit graph
  dependencies.

The project pins Nixpkgs and Home Manager 26.05 across Linux and Darwin to
avoid a transient reload assertion observed during inspection of 26.11.

## Deliberately unexposed s6 features

- `flag-essential` conflicts with exact-prune transitions owned by the
  selected generation.
- Servicedir `down` files are ignored as user policy; `autostart` controls
  membership in the generated `default` bundle.
- User-defined bundles would create out-of-band intent that the next exact
  apply removes.
- `s6-log` processors execute arbitrary pipeline commands and are outside the
  declarative logging surface.
- `s6-instance` templates have no s6-rc integration suitable for this model.

These omissions are policy choices, not unfinished renderer work.

## Research basis

- Nixpkgs `fca2dbd` (26.05): `lib/services` and the NixOS systemd modular
  service integration.
- Home Manager `4ce1902` (release 26.05): activation and generation linking.
- nix-darwin `c3e90c8` (26.05): LaunchDaemon option behavior.
- [s6-svscan readiness](https://skarnet.org/software/s6/s6-svscan.html),
  [fifodir permissions](https://skarnet.org/software/s6/fifodir.html), and
  [s6-svperms](https://skarnet.org/software/s6/s6-svperms.html).
- [exacl](https://github.com/byllyfish/exacl) for cross-platform ACL access.
- macOS `launchd.plist(5)` and `chmod(1)` behavior.

Next: [Verification](./verification.md).
