# kiota-generate-client

Regenerates the .NET API client with Kiota from the project's OpenAPI contract, then commits the result to the merge request branch. The client stays aligned with the contract without manual action, for instance when Renovate bumps the consumed contract (see [publish-openapi-contract](publish-openapi-contract.md)).

Source: [templates/kiota-generate-client.yml](../templates/kiota-generate-client.yml)

## Usage

```yaml
include:
  - component: $CI_SERVER_FQDN/<project-path>/kiota-generate-client@<version>
```

The calling project must declare the `build` stage (or the one passed as the `stage` input).

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `stage` | no | `build` | Stage of the job. |
| `image` | no | `mcr.microsoft.com/dotnet/sdk:10.0` | Image of the job. Must contain the .NET SDK and git. |
| `build_target` | no | `GenerateApiClient` | MSBuild target running the Kiota generation. |
| `commit_message` | no | `chore: regenerate Kiota client` | Message of the regeneration commit. Also used to avoid a loop (see Trigger). |
| `git_user_name` | no | `$GIT_AUTHOR` | Commit author. |
| `git_user_email` | no | `$GIT_AUTHOR_EMAIL` | Commit author's email. |

## Trigger

- Merge request pipelines only (`merge_request_event`).
- Never when the commit title equals `commit_message`: the commit pushed by the job triggers a pipeline, and that pipeline does not regenerate again.

## How it works

1. **NuGet source**: adds `$NUGET_SOURCE_URL` as `gitlab`, authenticated with `CI_JOB_TOKEN`.
2. **Tools**: `dotnet tool restore` installs Kiota from the project's tool manifest.
3. **Generation**: `dotnet build -t:<build_target>` runs the MSBuild target calling Kiota on the OpenAPI contract.
4. **Commit**: if `git status` shows changes, the job adds **every** modified file (`git add .`), commits with `commit_message`, and pushes to the merge request's source branch with `CI_JOB_TOKEN`. Without changes, it stops: `No change detected in the generated client`.

## Prerequisites

- The project defines the `build_target` MSBuild target, generating the client from the OpenAPI contract.
- Kiota is declared in the .NET tool manifest (`.config/dotnet-tools.json`).
- `NUGET_SOURCE_URL` is defined.
- `GIT_AUTHOR` and `GIT_AUTHOR_EMAIL` are defined, otherwise pass `git_user_name` and `git_user_email`.
- `CI_JOB_TOKEN` is allowed to push to the repository: *Settings > CI/CD > Job token permissions > Allow Git push requests to the repository*.
- The merge request's source branch is not protected against the job's push.

## Caveats

- `git add .` commits everything the build modified or created outside `.gitignore`, not only the client. Make sure build outputs are ignored.
- The job adds a commit to the merge request branch: pull before pushing to it again.

## Errors

| Symptom | Likely cause |
|---|---|
| `dotnet nuget add source` or `dotnet tool restore` fails | `NUGET_SOURCE_URL` missing or wrong, or tool missing from the manifest. |
| `dotnet build` fails (`target does not exist`) | The `build_target` target does not exist in the project. |
| `git commit` fails (`Please tell me who you are`) | `GIT_AUTHOR` / `GIT_AUTHOR_EMAIL` not defined. |
| `git push` fails (`403` / `not allowed`) | Push with `CI_JOB_TOKEN` not allowed in the project, or protected branch. |
