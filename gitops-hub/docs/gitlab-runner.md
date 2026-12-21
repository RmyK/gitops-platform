# GitLab Runner

## The token Secret

The token is never written in this repository: the values only reference the Secret by name (`runners.secret: gitlab-runner-token`). The Secret is created by Ansible (bootstrap-hub, `config-playbook.yaml --tags gitlab-runner`).

It must hold **two** keys, `runner-token` and `runner-registration-token`, the second one empty: that is the format the chart expects for a token created through the UI/API (prefixed `glrt-`), the legacy registration mechanism being unused. A Secret with only `runner-token` makes the pod fail at startup.

The token comes from GitLab: *Group > Settings > CI/CD > Runners > New group runner*.

## RBAC: restricted rights, not the chart's default

By default, the `gitlab-runner` chart (with `rbac.create: true` and no `rbac.rules`) asks for a Role with `*`/`*`/`*` on the core group, refused by the cluster: `hub-deployer`, which ArgoCD uses, does not have that level of rights itself, so it cannot grant it (Kubernetes escalation check). `values/gitlab-runner-values.yaml` provides explicit `rbac.rules` instead, limited to what the Kubernetes executor actually uses with this configuration (no autoscaler, no `namespace_per_job`, no `pod_disruption_budget`): `pods`, `pods/exec`, `pods/attach`, `pods/log`, `events`, `secrets`, `serviceaccounts`, `services`.

## Rootless Buildah: dedicated nodes, no privileged pod

Pipelines build their images with Buildah **rootless**, without a privileged container and without access to a Docker socket. That needs kernel capabilities only some nodes provide, and the whole configuration lives in `values/gitlab-runner-values.yaml`.

### Node targeting, twice

The `buildah-rootless` label and taint are declared **twice**, at two unrelated levels:

1. `nodeSelector` / `tolerations` at the root of the values: for the runner's **manager** pods (polling GitLab);
2. `runners.kubernetes.node_selector` / `node_tolerations` in `runners.config`: for the **job** pods, created dynamically by the executor.

Forgetting the second one is the trap: the manager runs, jobs start, and only the Buildah builds fail, on nodes that do not support them. The syntax of the second level is the runner's own and differs from Kubernetes' (`"buildah-rootless=true" = "NoSchedule"`, a string, not an object).

### `hostUsers: false` and the seccomp profile

The `pod_spec` patch named `buildah-rootless` applies to every job pod:

- `hostUsers: false`: gives the pod its own user namespace, which lets Buildah handle UIDs without being root on the node;
- a `Localhost` seccomp profile (`profiles/buildah-rootless.json`): the `RuntimeDefault` profile blocks system calls Buildah needs. **The file must be present on the node**, in the kubelet's seccomp directory, deployed outside this repository (node configuration). A pod referencing a missing profile stays in `CreateContainerError`, not `Pending`: the message comes from the runtime, not the scheduler.

This block depends on the feature flag `FF_USE_ADVANCED_POD_SPEC_CONFIGURATION = true`, declared just above in `runners.config`. Without it, `pod_spec` is **silently ignored**, and jobs run without any of these options.

### Container storage

Buildah writes to `/var/lib/containers` by default, unusable as is in a container. Two objects handle it:

- an `emptyDir` mounted on `/var/lib/containers` (ephemeral, per job, nothing shared nor cached between builds);
- a `buildah-storage` ConfigMap, declared through `extraObjects` in the same values (so managed by the chart, not in `manifests/`), providing a `storage.conf` with the `overlay` driver, mounted with `subPath` and pointed to by `CONTAINERS_STORAGE_CONF`.

Both mounts target the container named `build`, the name the Kubernetes executor imposes on the container running the job script: renaming it breaks the patch with no explicit error.

## Image pull policy

`runners.kubernetes.pull_policy = ["always", "if-not-present"]`: each job checks its image against the registry again, and only falls back to the node's local copy if that pull fails.

### Why: floating tags

Without it, the executor lets Kubernetes decide, i.e. `IfNotPresent` for any tag but `latest`. Yet a floating tag such as `mcr.microsoft.com/dotnet/sdk:10.0` points to an image that changes with every SDK patch. Each node kept the version it pulled first, and two jobs of the same pipeline could run with two different SDKs depending on the node. Symptom met: `NU1004` on `restore` in locked mode, the `packages.lock.json` generated with one SDK no longer matching the next job's.

With `always`, every job uses the tag's current version, whatever the node. The overhead is small: the runtime compares the manifest digest first and only downloads the layers missing from the node.

### The `if-not-present` fallback

The second policy only applies if the `always` pull fails (registry unreachable, quota reached): the job then starts with the image already on the node instead of failing. A registry outage does not block the CI; during it, versions may differ between nodes again.

Docker Hub quota: every job now queries the registry, even for an image already present. If `toomanyrequests` errors show up for images pulled from Docker Hub anonymously, the answer is a registry pull-through cache, not going back to `if-not-present`.

## Capacity

`concurrent: 16`, `replicas: 2` for the manager's HA: if the pod polling GitLab goes down, no new job is picked up until it restarts.

Each job requests `500m`/`1Gi` and is capped at `2`/`4Gi`. Compare with the number of nodes carrying the `buildah-rootless` label before raising `concurrent`: the 16 jobs can only land there.

## Network access from the jobs

The `gitlab-runners` namespace is an allowed source in the NetworkPolicies of `argocd` (sync triggered through the API), `openbao` (JWT auth for the CI/CD secrets) and `sonarqube` (analysis reports). A new access need from a pipeline is a rule to add on the target namespace's side, see [network-policies.md](network-policies.md).

## Official documentation

- [GitLab Runner chart](https://docs.gitlab.com/runner/install/kubernetes/)
- [Configure runner API permissions](https://docs.gitlab.com/runner/executors/kubernetes/#configure-runner-api-permissions)
- [Advanced pod spec configuration](https://docs.gitlab.com/runner/executors/kubernetes/#overwrite-generated-pod-specifications)
- [Set a pull policy](https://docs.gitlab.com/runner/executors/kubernetes/#set-a-pull-policy)
