# Cross-user observation

## Why a waiter exists

User trees have independent databases, so cross-user dependencies cannot be
direct graph edges. The renderer creates a waiter longrun in the consumer
tree, and the consumer depends on it locally.

The waiter:

1. resolves the provider account to its uid;
2. locates the provider service through the shared user runtime root;
3. waits with `s6-svwait -U` for notifying services or `-u` otherwise;
4. signals its own readiness on fd 3;
5. remains until the provider goes down, then restarts and waits again.

This gates startup but does not stop a running consumer if the provider later
disappears.

An absent provider and a provider the consumer may not observe are both simply
unavailable. Separate Home Manager evaluations cannot prove that a provider
declaration exists, so runtime retry is the portable behavior.

## Authorization belongs to the provider

The consumer requests a dependency but grants no access. The provider must
declare the observer:

```nix
supervision.services.database.s6.observableBy.users = [ "consumer" ];
```

The intended permissions are:

- the tree owner retains status, event, and control access;
- an authorized observer can inspect the named service's status and subscribe
  to readiness events;
- an observer cannot reach `supervise/control` or list service directories;
- unrelated users and observers cannot inspect the service.

## Exact ACL reconciliation

`nix-supervise-acl` is the sole mode and ACL writer on managed s6 paths. It
resolves manifest account names, derives paths from the tree contract, rejects
escapes and symlinked service state, then applies:

- traversal for the union of observers on the runtime directory, resolved
  live directory, and `servicedirs`;
- owner-only access on every individual service directory by default;
- traversal on the authorized service and `supervise` directories;
- event FIFO creation/removal without directory listing on `event`.

Leaves become private before ancestors gain traversal, avoiding temporary
exposure during first reconciliation.

The reconciler verifies, rather than repairs, supervisor-owned invariants for
`control`, `status`, and `event`. Supervisor paths appear asynchronously, so
it waits for observed services with a finite timeout.

## Why one writer matters

`s6-svperms` expresses one owner/group/public policy, while this interface
accepts multiple named users and groups. A later `chmod` is also unsafe on
Linux because it rewrites the POSIX ACL mask and can silently restrict named
entries. One read-compare-replace writer keeps retries convergent and
unchanged applies write-free.

On macOS, event ACEs intentionally omit `delete_child`: that permission can
bypass sticky-directory ownership checks and let one listener remove another
listener's FIFO. FIFO removal instead relies on sticky POSIX permissions
behind the observer-only traversal boundary.

## Races and identity changes

The ACL walk is convergent, not transactional. Failure can leave a mixture of
old and new per-path policy; apply records failure and a retry repairs it.
Revocation is also path-by-path, and an already-open listener may continue
receiving events until it closes.

Names are resolved on every reconcile through NSS on Linux and Directory
Services on macOS. Host-native modules include account state in their apply
triggers. Standalone Home Manager assumes host account identities remain
stable until its next activation; stale numeric ACL identity after external
uid reuse is outside its guarantee.

Next: [Portability](./portability.md).
