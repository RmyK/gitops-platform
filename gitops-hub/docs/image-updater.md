# ArgoCD Image Updater (automatic deployment to dev)

Watches the GitLab registry, detects new images of the application's microservices, and **rewrites the tag in [gitops-apps](../../gitops-apps) itself**. ArgoCD then deploys by reading that repository. Deployment stays 100 % GitOps: Image Updater never touches a cluster object, it only commits.

Scope: `dev` only. `rec` and `prod` are promoted by a manual CI job ([promote](../../ci-components/docs/promote.md)), with semantic versions.

## Install vs configuration: understand this split before changing anything

| What | Where | Why there |
|---|---|---|
| The `argocd-image-updater` chart (controller + CRD + ClusterRole) | Ansible, bootstrap-hub `init-playbook.yaml`, tag `image-updater` | It creates CustomResourceDefinitions and ClusterRoles, which the ArgoCD controller is deliberately not allowed to manage (see the `clusterResourceWhitelist` of `bootstrap/appproject-hub.yaml`) |
| The `ImageUpdater` resources | **here**, local chart `local-charts/image-updater/` (Application `image-updater`) | Namespaced (`argocd`), so within `hub-deployer`'s normal scope, and it is the part that changes with every new service |
| The 2 Secrets (registry, Git) | Ansible, `config-playbook.yaml`, tag `image-updater` | Like every hub secret: never through GitOps |

The other way round was tried first (chart deployed from `hub-charts-appset.yaml`): the sync fails on the CRDs and ClusterRoles, and widening the `clusterResourceWhitelist` to unblock it would give the ArgoCD controller rights on the cluster's foundations for a single tool. **Do not move the tool back into `hub-charts-appset.yaml`.**

## `ImageUpdater` resources rather than annotations on the Application

Image Updater used to be configured through annotations on each ArgoCD Application. Here the `ImageUpdater` CRD (`argocd-image-updater.argoproj.io/v1alpha1`) carries the same configuration in a separate object.

The benefit is structural: the application's Applications are declared in gitops-apps, not here. Annotations would have forced the deployment automation into the application repository; the CRD keeps all the hub's steering in the hub's repository. The link is `applicationRefs[].namePattern`, which targets the Application by name.

`namePattern` raises no error when it matches nothing. A renamed Application, or a misspelled pattern, simply means no update at all, with no message. Check against the actual list: `kubectl get applications -n argocd`.

## One entry per watched service

`ImageUpdater` resources are not written by hand: the local chart generates them from `local-charts/image-updater/values.yaml`:

- `defaults`: settings shared by every service (strategy, tag filter, secrets, GitOps repository and branch);
- `services`: one entry per watched Application, 3 fields.

```yaml
services:
  - app: sample-api-dev                                  # exact name of the ArgoCD Application (namePattern)
    image: registry.example.com/platform/sample-api      # watched image
    values: apps/sample-api/values-dev.yaml              # file rewritten in gitops-apps (writeBackTarget)
```

Generated resource, and what each field implies:

```yaml
spec:
  applicationRefs:
    - namePattern: "sample-api-dev"
      images:
        - alias: "app"
          imageName: "registry.example.com/platform/sample-api"
          commonUpdateSettings:
            updateStrategy: "newest-build"       # image build date, not the tag's alphabetical order
            allowTags: "regexp:^[0-9a-f]{8}$"    # short commit SHA tags only
            pullSecret: "pullsecret:argocd/gitlab-registry-image-updater"
          manifestTargets:
            helm:
              name: "image.repository"           # keys of the helm-microservice chart
              tag: "image.tag"
      writeBackConfig:
        method: "git:secret:argocd/gitops-apps-image-updater"
        gitConfig:
          repository: https://gitlab.example.com/platform/gitops/gitops-apps.git
          branch: main
          writeBackTarget: "helmvalues:/apps/sample-api/values-dev.yaml"
```

### `allowTags` + `newest-build` go together

`allowTags: "regexp:^[0-9a-f]{8}$"` only lets through 8-character hex tags, i.e. the short commit SHA pushed by the pipelines. Everything else is ignored: `latest`, branch tags, semantic versions. Without the filter, a moving `latest` would be a candidate, and the tag written to Git would no longer designate a precise version.

A SHA does not sort: `updateStrategy: "newest-build"` is therefore mandatory, the only strategy ranking candidates by the build date reported by the registry rather than by the tag's text. With the default strategy (`semver`), none of these tags is even considered valid.

Corollary: **an image rebuilt later from an old commit becomes "the newest"**. A troubleshooting rebuild on an old branch can make `dev` go back in time.

### `writeBackTarget`: the exact path of the values file, in the other repository

`helmvalues:/<path>` points to a file of gitops-apps. It derives from the Application's name, both coming from the same matrix ApplicationSet (`{{path.basename}}-{{env}}` x `$values/{{path}}/values-{{env}}.yaml`): Application `<folder>-dev` maps to `/apps/<folder>/values-dev.yaml`.

A missing path makes the write fail on Image Updater's side, not the ArgoCD sync: nothing appears in the UI, only the pod's logs tell. The first place to look for any "it does not update" symptom, the tool being silent by design:

```bash
kubectl logs -n argocd -l app.kubernetes.io/name=argocd-image-updater --tail=100
```

## The 2 Secrets, 2 opposite roles

- `gitlab-registry-image-updater` (type `dockerconfigjson`): **read** on the registry, to list the available tags. Group deploy token, scope `read_registry` only.
- `gitops-apps-image-updater` (type `Opaque`, keys `username`/`password`): Git **write**, to commit the new tag. Access token of the gitops-apps project only, scope `write_repository`, not at group level.

Their names are hardcoded **in `defaults` of `local-charts/image-updater/values.yaml`**. Renaming one side only breaks nothing visible: the ArgoCD sync stays green, and the updates just stop.

## Adding a service

1. Check the Application's exact name (`kubectl get applications -n argocd`) and its values file path.
2. Add an entry (`app`, `image`, `values`) to `services` in `local-charts/image-updater/values.yaml`.
3. Check that the project's pipelines push short-SHA tags, otherwise `allowTags` never keeps anything.
4. Merge: the `image-updater` Application generates the new `ImageUpdater` resource.
5. Confirm in the pod's logs that the image is detected; do not stop at ArgoCD's green sync.

## Official documentation

- [ArgoCD Image Updater](https://argocd-image-updater.readthedocs.io/en/stable/)
- [Update strategies](https://argocd-image-updater.readthedocs.io/en/stable/configuration/images/#update-strategies)
- [Write back methods](https://argocd-image-updater.readthedocs.io/en/stable/basics/update-methods/)
