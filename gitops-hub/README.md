# gitops-hub

Describes everything that runs on the **DevOps hub**: ArgoCD watches this repository and keeps the cluster in sync with it. Editing a file + merging = automatic deployment. No manual `kubectl apply`.

The hub hosts the team's tooling: OpenBao (CI/CD secrets), SonarQube, Flagsmith (feature flags), GitLab Runner (rootless Buildah builds), and a full LGTM monitoring stack (Mimir, Loki, Tempo, Grafana, Alloy) that also collects the workload clusters. ArgoCD itself, and everything cluster-scoped, is installed beforehand by [bootstrap-hub](../bootstrap-hub).

## Structure

```
root-app.yaml        Entry point: tells ArgoCD to watch apps/ (app of apps)
apps/
  hub-charts-appset.yaml         One ApplicationSet, one Application per tool based on an upstream Helm chart
  hub-monitoring-appset.yaml     ApplicationSet of the LGTM monitoring stack (Mimir, Grafana, Loki, Tempo, Alloy)
  monitoring-agents-appset.yaml  ApplicationSet of the telemetry agents (Alloy) on the workload clusters, sending to the hub
  hub-manifests.yaml             Every raw manifest of manifests/, no chart
  monitoring-content.yaml        Kustomize Application: Grafana dashboards and Mimir rules of monitoring-content/
  image-updater.yaml             Local chart local-charts/image-updater/
  appproject-sync.yaml           Applies bootstrap/ automatically
values/              Helm values of each tool, kept separate to stay readable
  agents/            Values of the agents on the workload clusters: shared, then one file per cluster
monitoring-content/  Grafana dashboards (JSON) and Mimir alert rules (YAML), see docs/monitoring.md
manifests/           Raw manifests (no Helm chart behind), one subfolder per kind
  backups/             OpenBao snapshot, SonarQube and Flagsmith pg_dump (PVC + CronJob, rotation)
  certificates/        cert-manager Certificates, one per exposed tool
  databases/           Dedicated Postgres StatefulSets (SonarQube, Flagsmith)
  monitoring/          CronJob bucket-usage: how full the monitoring stack's S3 buckets are
  network-policies/    Network isolation, one file per namespace
  routing/             Traefik IngressRoutes, one file per exposed tool
local-charts/
  image-updater/       ImageUpdater resources, generated from the list of watched services
bootstrap/           AppProjects (hub, monitoring-agents), applied by appproject-sync
scripts/             One-off operations run by hand, outside ArgoCD
docs/                One file per tool or cross-cutting topic
```

## Documentation

Per tool:

- [GitLab Runner](docs/gitlab-runner.md): rootless Buildah on dedicated nodes, minimal RBAC, pull policy for floating tags
- [OpenBao](docs/openbao.md): GitLab JWT auth with per-project templated policies, Raft HA, zero-downtime storage migration
- [SonarQube](docs/sonarqube.md): dedicated Postgres, community branch plugin, storage migration
- [Flagsmith](docs/flagsmith.md): chart pitfalls, NFS adaptations for Postgres, admin bootstrap
- [ArgoCD Image Updater](docs/image-updater.md): automatic dev deployments, written back to Git
- [Monitoring, LGTM stack](docs/monitoring.md): multi-tenant stack on S3 without persistent volumes, telemetry entry point, agents, alerts and dashboards as code

Cross-cutting:

- [NetworkPolicies](docs/network-policies.md)
- [TLS certificates](docs/certificates.md)
- [Routing (Traefik IngressRoute)](docs/routing.md)
- [Backups (OpenBao snapshot, pg_dump, rotation, restore tests)](docs/backups.md)

## Bootstrap

Once, after bootstrap-hub's `init-playbook.yaml`:

```bash
kubectl apply -f apps/appproject-sync.yaml   # creates the AppProjects, then maintains them
kubectl apply -f root-app.yaml               # everything else follows from apps/
```

ArgoCD needs read access to the GitOps repositories: a `repo-creds` Secret, scoped by URL prefix, covers every repository under the GitOps group (including gitops-apps) with a single read-only group access token:

```bash
kubectl create secret generic gitops-repo-creds -n argocd \
  --from-literal=type=git \
  --from-literal=url=https://gitlab.example.com/platform/gitops \
  --from-literal=username=<token-name> \
  --from-literal=password=<token>
kubectl label secret gitops-repo-creds -n argocd argocd.argoproj.io/secret-type=repo-creds
```

## Adding a tool

**Based on a Helm chart** (the common case):

1. Add an element to `apps/hub-charts-appset.yaml` (or `apps/hub-monitoring-appset.yaml` for a monitoring component): `name`, `chartRepoURL`, `chart`, `chartVersion`, `valuesFile`, `destNamespace`. No new `apps/*.yaml` file.
2. Create `values/<tool>-values.yaml`.
3. Check the actual values keys before committing, never guess: `helm show values <repo>/<chart> --version <version>`.
4. Add the chart repository to `sourceRepos` in `bootstrap/appproject-hub.yaml` (applied by `appproject-sync`).
5. If the tool has a subtlety worth explaining, write `docs/<tool>.md`.
6. Merge on `main`.

**Raw manifests**: drop the YAML file into the matching subfolder of `manifests/`. Nothing to add in `apps/`: `hub-manifests` uses `directory.recurse: true`. The flip side: an invalid YAML or an object refused by RBAC puts the **whole** `hub-manifests` Application in error, not only the faulty object. The error message in the ArgoCD UI names the resource: start there.

**Dashboards and alert rules**: in `monitoring-content/`, declared in `kustomization.yaml` (otherwise silently ignored). See [docs/monitoring.md](docs/monitoring.md#dashboards-and-rules-as-code).

## A tool creating CRDs or ClusterRoles does not go through this repository

The `clusterResourceWhitelist` of `bootstrap/appproject-hub.yaml` only allows one cluster-scoped kind (`ClusterRoleBinding`), and `hub-deployer`'s actual RBAC is even narrower (see the comment in the file and [bootstrap-hub/docs/rbac-design.md](../bootstrap-hub/docs/rbac-design.md)). A chart installing CRDs or ClusterRoles cannot be deployed from here: the sync fails, and widening the list would give the ArgoCD controller the right to change the cluster's foundations.

Those components are installed through Ansible (bootstrap-hub), once, outside GitOps. That is the split chosen for ArgoCD Image Updater: the chart (CRD + ClusterRole) on the Ansible side, the namespaced `ImageUpdater` resources here.

## AppProjects: synced automatically through `appproject-sync`

`bootstrap/appproject-hub.yaml` restricts which sources the hub Applications may use and which namespaces they may deploy to. `apps/appproject-sync.yaml` applies any change to it automatically.

Deliberate exception: `appproject-sync` stays in `project: default` for good, never `project: hub`: it manages the `hub` AppProject itself, and cannot depend on a project it creates.

`monitoring-agents` is a separate AppProject: it only targets the `monitoring` namespace of the workload clusters, with nothing cluster-wide, while `hub` targets the hub only.

## Renaming an object (metadata.name) leaves an orphan on the cluster

ArgoCD compares what is declared with what exists, **by name**: renaming an object (`metadata.name`) means "create a new one" to ArgoCD, not "rename the old one". The old object **stays on the cluster forever**; `prune: true` does not delete it, since it is no longer recognised as managed once its name is gone from the repository.

On every rename (file, `metadata.name`, or move to another kind): delete the old object by hand, on top of committing the new name.

```bash
kubectl delete <kind> <old-name> -n <namespace>
```

Same trap one level up: renaming an Application (or an element `name` in an ApplicationSet) leaves the old Application declared, still owning the same objects as the new one, both fighting over them until the old one is deleted.

## Secrets are never in this repository

No token nor password lives here. Manifests and values only reference Secrets **by name**, created elsewhere:

| Secret | Used by | Created by |
|---|---|---|
| `gitlab-runner-token` | GitLab Runner chart | Ansible, `config-playbook.yaml --tags gitlab-runner` |
| `sonarqube-monitoring-passcode`, `sonarqube-postgresql-password` | SonarQube chart, Postgres StatefulSet, `pg_dump` CronJob | Ansible, `--tags sonarqube` |
| `flagsmith-postgresql-password`, `flagsmith-database-url`, `flagsmith-api-secret-key` | Postgres StatefulSet, Flagsmith chart, `pg_dump` CronJob | Ansible, `--tags flagsmith` |
| `gitlab-registry-image-updater`, `gitops-apps-image-updater` | ArgoCD Image Updater | Ansible, `--tags image-updater` |
| `mimir-s3`, `loki-s3`, `tempo-s3` | Mimir, Loki, Tempo, bucket-usage CronJob | Ansible, `--tags monitoring` |
| `grafana-admin`, `grafana-gitlab-oauth` | Grafana chart | Ansible, `--tags monitoring` |
| `telemetry-auth` | Traefik middleware of the telemetry entry point | Ansible, `--tags monitoring` |
| `<tool>-secret-tls` | Traefik IngressRoutes | cert-manager, from the `Certificate`s of `manifests/certificates/` |
| `gitops-repo-creds` | ArgoCD, to read the GitOps repositories | `kubectl`, once (see Bootstrap) |

**A Secret or key name changed here must be changed on both sides**: the mismatch does not show at ArgoCD sync time (which does not check that a referenced Secret exists), only later, when the pod mounting it stays stuck at startup.

Tokens to renew: the group access token of `gitops-repo-creds` (read-only, `read_repository`), and Image Updater's two tokens. Their expiry does not stop anything running: ArgoCD (or Image Updater) just stops seeing new commits, silently. Put the expiry dates in a calendar.

## Official documentation

- [ArgoCD - App of Apps pattern](https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/)
- [ArgoCD - Multiple Sources for an Application](https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/)
- [Traefik - IngressRoute](https://doc.traefik.io/traefik/routing/providers/kubernetes-crd/)
