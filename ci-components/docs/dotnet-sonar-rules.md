# dotnet-sonar-rules

Replaces the `rules` of the `dotnet-sonar` job of the to-be-continuous .NET template, so it works with a `SONAR_TOKEN` fetched from OpenBao by [fetch-secrets](fetch-secrets.md).

Source: [templates/dotnet-sonar-rules.yml](../templates/dotnet-sonar-rules.yml)

## Why

The to-be-continuous job excludes itself from the pipeline when `SONAR_TOKEN` is empty. But `rules` are evaluated when the pipeline is created, before `fetch-secrets` runs: at that point, the variable coming from the dotenv artifact does not exist yet, and the job would always be excluded.

This component therefore only tests `SONAR_HOST_URL`.

## Usage

```yaml
include:
  - component: $CI_SERVER_FQDN/<to-be-continuous-path>/dotnet@<version>
  - component: $CI_SERVER_FQDN/<project-path>/fetch-secrets@<version>
    inputs:
      secret-keys: "sonar-token"
  - component: $CI_SERVER_FQDN/<project-path>/dotnet-sonar-rules@<version>

variables:
  SONAR_HOST_URL: "https://sonarqube.devops.example.com"
```

The component has no input.

## Rules applied

1. If `SONAR_HOST_URL` is missing or empty: the job is not created.
2. Otherwise: the `.test-policy` rules of the to-be-continuous template apply.

## Prerequisites

- The to-be-continuous .NET template is included: it defines the `dotnet-sonar` job and the hidden `.test-policy` job.
- `SONAR_HOST_URL` is defined in the project or the group.
- `SONAR_TOKEN` is provided at run time, typically by `fetch-secrets` with the `sonar-token` key.

## Caveats

- The job is no longer excluded when the token is missing. If `fetch-secrets` fails or does not provide `SONAR_TOKEN`, the Sonar analysis fails.
- To receive the dotenv variable, `dotnet-sonar` must inherit the artifacts of `fetch-secrets`. If the template restricts its `needs`, `fetch-secrets` must be in them.
