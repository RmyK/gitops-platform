# ArgoCD Image Updater

Image Updater watches the registry and, in `dev` only, commits every new image tag into [gitops-apps](../../gitops-apps) (write-back to Git, not a live override): the Git history stays the single source of truth. `rec` and `prod` are promoted by a manual CI job instead ([ci-components/promote](../../ci-components/docs/promote.md)).

## Why deployed by `init-playbook.yaml` and not through GitOps

The extension creates CRDs and ClusterRoles, two kinds of resources the ArgoCD controller is deliberately not allowed to manage (see [rbac-design.md](rbac-design.md)). Deploying it through GitOps would mean widening `hub-deployer`, exactly what that design refuses. Only the `ImageUpdater` resources, which are namespaced, are managed through GitOps ([gitops-hub/local-charts/image-updater](../../gitops-hub/local-charts/image-updater)).

## What `init-playbook.yaml` does (tag `image-updater`, also covered by `argocd`)

Helm release `argocd-image-updater` in the `argocd` namespace, version pinned by `argocd_image_updater_chart_version` (never "latest"). Two values are passed to the chart:

```yaml
config:
  "git.user": "{{ image_updater_git_user }}"
  "git.email": "{{ image_updater_git_email }}"
```

That is the author identity of the write-back commits, the one shown in the GitOps repository history. It is independent from the account that authenticates to push, which comes from the Secret below. Three distinct identities coexist, on purpose: the registry deploy token user, the GitOps access token user, and this commit author.

## What `config-playbook.yaml` does (tag `image-updater`)

Two Secrets, from the single file `group_vars/argocd-image-updater-secret.yaml`:

- `gitlab-registry-image-updater` (type `kubernetes.io/dockerconfigjson`): reads the image tags from the registry, with a group deploy token scoped `read_registry` only;
- `gitops-apps-image-updater` (type `Opaque`, keys `username` and `password`): writes to `gitops-apps`, with a **project** access token scoped `write_repository` only. Project, not group: Image Updater never has to write anywhere else.

Both accounts are checked independently: if only one is filled in, its Secret is created and the other is skipped.

The Secret name and its two keys must match, character for character, what the `ImageUpdater` resources declare for the write-back. A mismatch does not break the playbook; it breaks the write-back, only when Image Updater attempts its first commit.
