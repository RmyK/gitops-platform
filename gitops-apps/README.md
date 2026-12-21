# gitops-apps

GitOps repository describing **which version of which microservice runs in which environment** on the workload clusters (qual and prod). ArgoCD, running on the DevOps hub, watches it: a merge on `main` is a deployment.

Three actors write to it:

| Actor | Environments | Tag format |
|---|---|---|
| Humans | all (configuration, environment variables, resources) | |
| ArgoCD Image Updater (automatic) | `dev` | short commit SHA, 8 hex characters |
| CI job `promote` (manual button in the pipeline) | `rec-*`, `prod-*` | `X.Y.Z` |

## Structure

```
root-app.yaml                          Entry point: watches applicationsets/ (no prune, on purpose)
applicationsets/
  microservices-appset.yaml            apps/* x environments = one ArgoCD Application each
  appproject-sync.yaml                 Keeps bootstrap/ in sync (the AppProject itself)
bootstrap/
  appproject-shop.yaml                 Allowed destinations: the application namespaces only
apps/
  sample-api/values-<env>.yaml         Helm values of one microservice for one environment (template)
docs/
  resources-and-probes.md              How to size requests/limits and write probes
```

## How it works

- The `shop-microservices` ApplicationSet uses a **matrix generator**: every folder under `apps/` times every environment of its list. The generated Application is named `<folder>-<env>`, e.g. `sample-api-rec-blue`.
- Each Application has **two sources**: the generic chart [helm-microservice](../helm-microservice) and the `values-<env>.yaml` file from this repository (`$values` reference).
- The `shop` AppProject restricts destinations to the listed application namespaces and allows no cluster-scoped resource: a typo in a values file cannot deploy into `argocd` or `kube-system`.
- `root-app.yaml` and `appproject-sync.yaml` run in the `default` project on purpose: the first manages ApplicationSets in the `argocd` namespace, which `shop` forbids; the second creates the `shop` project itself.

### Environments

| `env` | Namespace | Cluster |
|---|---|---|
| `dev` | `dev-shop` | qual |
| `rec-blue` / `rec-green` | `rec-shop-blue` / `rec-shop-green` | qual |
| `prod-blue` / `prod-green` | `prod-shop-blue` / `prod-shop-green` | prod |

Blue/green: both colours run side by side, and the switch happens at the routing layer, outside this repository. A promotion targets one colour at a time (`promote-rec-blue`, `promote-rec-green`...).

## Adding a microservice

The folder name **must match the GitLab project name** (`$CI_PROJECT_NAME`): the `promote` job writes to `apps/$CI_PROJECT_NAME/values-<env>.yaml` by default.

1. Copy `apps/sample-api/` to `apps/<project>/` and adjust each file (image, `fullnameOverride`, variables).
2. Keep **one file per environment of the ApplicationSet**: a missing file means an Application in error.
3. Merge on `main`: ArgoCD creates the Applications, no ApplicationSet file to touch.
4. For automatic updates in `dev`, add the service to the Image Updater chart of the hub (`gitops-hub/local-charts/image-updater/values.yaml`).

On the CI side, the project needs an image tagged with the 8-character short SHA, a `docker-publish` job, and one `promote` include per environment (see [ci-components](../ci-components)).

If the service is exposed:

```yaml
ingress:
  enabled: true
  className: traefik
  host: sample-api.dev-shop.example.com
  tls: true
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt
    traefik.ingress.kubernetes.io/router.entrypoints: websecure
```

### Adding an environment or a namespace

1. Create the namespace and its scoped RBAC: [bootstrap-cluster](../bootstrap-cluster) (`--tags rbac`, `--tags registry`).
2. Declare it on the hub side: [bootstrap-hub](../bootstrap-hub) (`qual_namespaces` / `prod_namespaces`, `--tags clusters`).
3. Add the destination to `bootstrap/appproject-shop.yaml` and the environment to the ApplicationSet list.
4. Add `values-<env>.yaml` to **every** folder under `apps/`.

## Day-to-day operations

| Need | Action |
|---|---|
| Change an environment variable | Edit `values-<env>.yaml` |
| Rollback | Put the previous `image.tag` back in `values-<env>.yaml` |
| Size resources and probes | `resources`, `readinessProbe`, `livenessProbe` in `values-<env>.yaml` ([guide](docs/resources-and-probes.md)) |

## Pitfalls

- Deleting an ApplicationSet file would delete all the Applications it generates: `root-app.yaml` has no `prune` on purpose.
- `image.tag` is anchored (`&imageTag`) and reused (`*imageTag`) for the service version: `yq` keeps the alias when the promotion job rewrites the tag.
