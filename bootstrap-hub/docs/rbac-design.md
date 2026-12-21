# ArgoCD RBAC design: read cluster-wide, write per namespace

## Why restrict ArgoCD when we are cluster-admin anyway

The human identity running these playbooks is `cluster-admin`; a separate, narrower "platform-admin" role for humans would add nothing.

Restricting the **ArgoCD controller** is a different matter: it is third-party code, running unattended on every sync, applying whatever the Git repositories and the Helm charts they reference contain. Its blast radius is limited regardless of the humans' rights.

## Why not ArgoCD's "namespaced" mode

We first registered the local cluster through a Secret with a `namespaces` field, to restrict ArgoCD's cache to the hub namespaces. It works, but with a side effect ArgoCD does not document clearly: once a cluster is registered that way, ArgoCD **refuses outright** to manage any cluster-scoped resource (`ClusterRole`, `ClusterRoleBinding`, CRD...), even when RBAC would allow it. Not a lack of rights, a hard rule of the mode.

It produced several opaque blockers (the OpenBao agent injector, then `openbao-server-binding`), fixed one by one with cache exclusions; every new chart could reveal a new one, with no way to know in advance.

That mode is designed for **multi-tenancy**: several teams that do not trust each other, sharing one ArgoCD instance. That is not the hub's situation: one team, one ArgoCD per purpose. (The workload clusters are a different case: there, the `namespaces` field matches the namespace-scoped rights ArgoCD actually has, see [bootstrap-cluster](../../bootstrap-cluster).)

## The chosen design: split read and write, each with the right binding type

- **`hub-cluster-access`**: broad read (`get`/`list`/`watch` on everything), plus a very narrow write reserved for what can only be granted through a `ClusterRoleBinding`: `ClusterRoleBinding` itself, and `bind` scoped by name to `system:auth-delegator`, nothing else. Bound with a `ClusterRoleBinding`, cluster-wide.
- **`hub-deployer`**: namespaced writes, restricted kind by kind (never a wildcard). Bound with a `RoleBinding`, **one per hub namespace**, never with a `ClusterRoleBinding`.

The scoped `bind` is what lets the OpenBao chart, deployed by ArgoCD, create its own `openbao-server-binding` (OpenBao needs `system:auth-delegator` to have ServiceAccount tokens reviewed for its Kubernetes auth), without ever being able to bind `cluster-admin`.

## The pitfall: the binding's scope, not the rule's content

The same RBAC rule (e.g. `create` on `clusterrolebindings`) has **no effect** when granted through a `RoleBinding`: a `RoleBinding` structurally can never grant rights on a cluster-scoped resource (`ClusterRoleBinding`, `Node`, `PersistentVolume`...), whatever the referenced `ClusterRole` contains.

We had first added that rule to `hub-deployer` (only bound through `RoleBinding`s). `kubectl auth can-i` answered "yes" (misleading: it does not check the consistency between binding type and resource type), but every real attempt failed with `forbidden`.

Fix: move these two rules out of `hub-deployer` into `hub-cluster-access`, already bound cluster-wide for reads. The binding's scope finally matches the kind of resource targeted.

## Why not a single broad role

A `ClusterRoleBinding` pointing straight at `hub-deployer` would have opened all its namespaced writes to the whole cluster by mistake. Hence two distinct ClusterRoles, never merged beyond what is strictly needed.

## Second pitfall: rules are a cartesian product

A rule listing several `apiGroups` and several `resources` grants every combination, not the pairs one had in mind (e.g. `configmaps` in group `apps`, which does not exist, alongside `deployments` in core, which does not either). Every role here has **one block per actual apiGroup**.

## Cache exclusions

`resource.exclusions` (ArgoCD values) still lists third-party CRDs we never manage (Traefik Hub, Trident, Gateway API). Not to avoid an RBAC error (cluster-wide read covers them), but to keep ArgoCD's cache from watching objects that never concern us.
