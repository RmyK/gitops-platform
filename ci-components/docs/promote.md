# promote

Promotes the image built on a production branch (`PROD_REF`) to an environment: computes the version, retags the image in the registry, updates the environment's values file in the GitOps repository, then tags the source commit.

Source: [templates/promote.yml](../templates/promote.yml)

## Usage

One `include` per environment. Each include creates a `promote-<environment>` job, i.e. one button per environment in the pipeline.

```yaml
stages:
  - build
  - publish

include:
  - component: $CI_SERVER_FQDN/<project-path>/promote@<version>
    inputs:
      environment: rec-blue
  - component: $CI_SERVER_FQDN/<project-path>/promote@<version>
    inputs:
      environment: prod-blue
      tier: production
```

The calling project must declare a `publish` stage.

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `environment` | yes | | Target environment (`rec-blue`, `rec-green`, `prod-blue`...). Used for the job name, the GitLab environment and the values file. |
| `gitops-repo` | no | `gitlab.example.com/platform/gitops/gitops-apps.git` | GitOps repository holding the values files, without the scheme. |
| `values-path` | no | empty, i.e. `apps/$CI_PROJECT_NAME/values-<environment>.yaml` | Path of the values file in the GitOps repository. Computed at run time when empty. |
| `needs-job` | no | `docker-publish` | Job publishing the image. Promotion is only offered once it is done. |
| `git-user` | no | `promotion` | Name used for the commits and tags created by the promotion. |
| `git-email` | no | `promotion@example.com` | Email of the commits and tags. Must comply with the instance's push rules. |
| `image` | no | `alpine/git:latest` | Image of the job. Must contain git and allow `apk add`. |
| `tier` | no | `staging` | GitLab deployment tier of the environment. |

## Trigger

- Only on branches matching `PROD_REF` (`main` by default).
- Manual job (`when: manual`, with a confirmation prompt) and `allow_failure: true`: it does not block the pipeline.
- Waits for `needs-job`, without fetching its artifacts.

## How it works

1. **Version**
   - If the commit already carries an `X.Y.Z` tag, that version is reused (promoting an existing version to another environment).
   - Otherwise, `git-cliff --bumped-version` computes the next version from the conventional commits.
   - If the computed version equals the last `X.Y.Z` tag, the job fails: since that version, no commit implies a bump (only `chore`, `ci`, `docs`, `test`...). At least one `feat` or `fix` is needed to promote.
   - If that tag already exists on another commit, the job fails: the commit predates a published version.
2. **Image retag**: `skopeo copy --all` copies `$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA` to `$CI_REGISTRY_IMAGE:<version>` (all architectures). The promoted image is byte-for-byte the one that was tested: no rebuild.
3. **GitOps update**: clones `gitops-repo`, writes the version into `.image.tag` of the `values-path` file with `yq`, commits and pushes straight to `main` of the GitOps repository. ArgoCD then deploys the new version.
4. **Source commit tag**: if the version was just computed, an annotated `X.Y.Z` tag is created on the commit and pushed to the project. If the commit was already tagged, nothing is pushed.

Promoting the same commit to a second environment therefore reuses the version and the image already created.

## Multi-image projects

`.promote-base` carries the whole logic and takes a `PROMOTE_TARGETS` list of `image|values-file` pairs: a project releasing several images under one version extends it with its own job, instead of including the component once per image.

## Prerequisites

- `needs-job` publishes the image under the `$CI_COMMIT_SHORT_SHA` tag in `$CI_REGISTRY_IMAGE`.
- `PROD_REF` is defined: the to-be-continuous templates provide it, and the project can override it to add branches (`release-*`...).
- The project uses conventional commits and a git-cliff configuration producing `X.Y.Z` versions, without a `v` prefix: `vX.Y.Z` tags are not recognised as existing versions.
- The `values-path` file exists in the GitOps repository and holds the image version under `image.tag`.
- `PROMOTION_TOKEN` is available to the job, with write access to the GitOps repository (push to `main`) and the right to create tags on the calling project. Since the job does not fetch artifacts, it cannot come from `fetch-secrets` without adjusting `needs`: define it as a protected, masked CI/CD variable.
- `GIT_DEPTH: "0"` is forced to get the whole history and the tags.

## Errors

| Message | Likely cause |
|---|---|
| `No versionable change since version <tag>.` | No `feat` nor `fix` since the last version. Push a commit bringing one, or promote the already tagged commit. |
| `Version <version> already exists on another commit...` | Promoting a commit older than the last published version. Promote a more recent commit, or the tagged one. |
| `skopeo copy` fails | Image `$CI_COMMIT_SHORT_SHA` missing from the registry, or insufficient rights. |
| `git clone` or `git push` fails | `PROMOTION_TOKEN` missing, expired, or without write access. |
| `nothing to commit` | The environment already runs this version (promotion rerun). |
| GitOps push `rejected` | Another commit landed on the GitOps repository during the job. Rerun the job. |
