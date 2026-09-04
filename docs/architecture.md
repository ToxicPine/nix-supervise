# Architecture

## Core model

A *tree* is one `s6-svscan` process, its scan directory, and one independently
managed s6-rc live database. A tree has one Unix owner. System-scope services
share a root-owned tree; user services use separate uid-named trees.

```mermaid
flowchart TD
    generation[Selected Nix generation]
    apply[Generation-bound apply command]
    database[Writable s6-rc live database]
    host[Host adapter]
    scan[s6-svscan tree]
    processes[Supervised processes]

    generation -->|renders immutable bundle| apply
    apply --> database
    host --> scan
    database --> scan
    scan --> processes
```

The host starts the empty tree. A *producer*—Home Manager or the selected
NixOS/nix-darwin generation—renders and applies the desired service bundle.
The host does not discover profiles or choose bundles.

## Responsibility boundaries

| Component | Owns | Does not own |
|---|---|---|
| Portable schema and renderer | Service definitions, stable names, s6-rc graph, scripts, manifest | Host boot or process supervision |
| Tree runner | Runtime boundary, scan readiness and its notification, runtime-epoch cleanup, ordered tree shutdown | Desired service set |
| Apply program | Per-tree serialization, database initialization/update, staged inputs, ACL reconciliation, exact target transition | Starting the outer scan or selecting boot intent |
| Host adapter | systemd, launchd, or parent s6-rc wiring for the outer tree and generation-bound apply command | Individual service units |
| s6/s6-rc | Child process supervision, readiness, graph transitions, reverse-order shutdown | Nix generation selection |

Home Manager consumes the same tree contract as host-native modules and does
not depend on systemd or launchd.

## Tree and host contract

The shared contract carries:

- a stable logical tree name;
- the owner name and home directory;
- either a fixed runtime directory or a host-wide root for uid-named trees;
- the persistent state directory.

Rendering, generated scripts, apply commands, and host adapters share this
value rather than reconstructing paths. Cross-user producers must use the same
user runtime root.

Before apply runs, the host must provide:

- an owner-writable runtime directory at a non-root absolute path;
- a running `s6-svscan` on `<runtime-directory>/scan`;
- a host-owned traversal-only parent for uid-named user trees;
- the runtime tools and closures;
- an ACL-capable filesystem when `observableBy` is used.

Apply probes the scan; it never starts one or infers the init system. The
shared runner implements the contract in `user` and `fixed` modes. An existing
scan manager may be used if it matches the path, ownership, freshness, and
shutdown semantics.

For cross-user dependencies, start every empty user scan before applying any
bundle. Bundles may then apply concurrently: consumer waiters can start before
providers without coupling their activation order.

## State and intent

The selected Nix generation is the only service intent. Runtime data may
describe what is currently live, but must never decide what returns after
boot.

| Persistent, generation-selected | Runtime facts |
|---|---|
| Service bundle in the Nix store | Writable database copy and `live` link |
| Apply command embedded in the generation | Scan directory and readiness marker |
| Logs and configuration under `stateDirectory` | Environment snapshot, runtime manifest, apply lock |
| | Indirect roots retained for the current runtime epoch |

The runtime manifest records the live database plus database, ACL, and target
outcomes for retries; it is not boot intent.

## Producer rule

Exactly one producer owns the desired bundle for a uid-named tree. A
host-native declaration and a Home Manager declaration for the same owner are
not additive: both perform exact-prune transitions and would replace each
other's service set. The manifest records producer identity and apply warns if
it changes.

System-tree services share one database even when run scripts select different
Unix users, so their dependencies remain direct graph edges.

Next: [Lifecycle and failure model](./lifecycle.md).
