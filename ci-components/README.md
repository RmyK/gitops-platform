# ci-components

Reusable GitLab CI/CD components ([CI/CD catalog](https://docs.gitlab.com/ci/components/)), shared by the application projects. They complement the [to-be-continuous](https://to-be-continuous.gitlab.io/doc/) templates (build, test, scan, publish) with what is specific to this platform: secrets from OpenBao, promotion through GitOps, API contracts.

## Usage

```yaml
include:
  - component: $CI_SERVER_FQDN/<project-path>/<component>@<version>
    inputs:
      ...
```

Versions are published to the catalog on every tag of the repository.

## Components

| Component | Required stage | Purpose | Documentation |
|---|---|---|---|
| `fetch-secrets` | `prepare` | Reads secrets from OpenBao with a short-lived GitLab JWT (no static token) and exposes them to the next jobs through a dotenv artifact. | [docs/fetch-secrets.md](docs/fetch-secrets.md) |
| `promote` | `publish` | Computes the version (git-cliff), retags the image (skopeo), updates the GitOps repository for one environment and tags the commit. Manual job on the `PROD_REF` branches. | [docs/promote.md](docs/promote.md) |
| `dotnet-sonar-rules` | | Replaces the `rules` of the to-be-continuous `dotnet-sonar` job so it works with a `SONAR_TOKEN` coming from OpenBao. | [docs/dotnet-sonar-rules.md](docs/dotnet-sonar-rules.md) |
| `publish-openapi-contract` | `package-build` | Publishes the OpenAPI contract of a .NET API to the generic package registry, only when it changed. On `main`. | [docs/publish-openapi-contract.md](docs/publish-openapi-contract.md) |
| `kiota-generate-client` | `build` | Regenerates the Kiota API client from the OpenAPI contract and commits the result to the merge request branch. | [docs/kiota-generate-client.md](docs/kiota-generate-client.md) |
| `sarif-converter` | | Serves the `sarif-converter` binary to the to-be-continuous .NET jobs from an internal mirror, to avoid gitlab.com's 429 errors. | [docs/sarif-converter.md](docs/sarif-converter.md) |

## How they fit together

```
 merge request ── build ── kiota-generate-client (client follows the consumed contract)
       │
 main ─┼─ fetch-secrets (OpenBao, JWT) ── dotnet-build ── dotnet-sonar (dotnet-sonar-rules)
       │                                       └── publish-openapi-contract ── Renovate in consumers
       └─ docker-publish (image:<sha8>)
             ├── dev: ArgoCD Image Updater commits the new tag (no CI job)
             └── promote-rec-blue / promote-prod-green ... (manual) ── gitops-apps ── ArgoCD
```
