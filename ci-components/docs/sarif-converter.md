# sarif-converter

Serves the `sarif-converter` binary to the `dotnet-build` and `dotnet-semgrep` jobs of the to-be-continuous .NET template from an internal mirror, instead of downloading it from gitlab.com.

Source: [templates/sarif-converter.yml](../templates/sarif-converter.yml)

## Why

The to-be-continuous template downloads `sarif-converter` from gitlab.com in every job. With many jobs behind one egress IP, that triggers 429 errors (limit of 60 requests per hour per IP), and can cache a bogus binary (the error page instead of the executable).

This component drops the mirror's binary into `$DOTNET_CLI_HOME/bin/sarif` before the job's script. The template finds it already there and downloads nothing. The file is overwritten in every job, which also neutralises a poisoned cache.

## Usage

```yaml
include:
  - component: $CI_SERVER_FQDN/<to-be-continuous-path>/dotnet@<version>
  - component: $CI_SERVER_FQDN/<project-path>/sarif-converter@<version>
```

## Inputs

| Input | Default | Purpose |
|---|---|---|
| `mirror-project` | `platform/ci-tools` | GitLab project hosting the `sarif-converter` mirror. |
| `version` | `latest` | Version of the generic package to download. |

The binary is read from the mirror project's generic package registry:

```
<mirror-project>/packages/generic/sarif-converter/<version>/sarif-converter-linux-<arch>
```

`<arch>` comes from the to-be-continuous function `_dotnet_cpu_architecture`.

## Prerequisites

- The to-be-continuous .NET template is included before this component: it defines `.dotnet-env-base`, `.dotnet-base` and the shell functions used (`log_info`, `maybe_install_packages`, `_dotnet_cpu_architecture`).
- The mirror project publishes the `sarif-converter` generic package in the requested version, for each architecture used. With the default `latest`, a version literally named `latest` must exist.
- The calling project's `CI_JOB_TOKEN` can access the mirror's registry (job token allowlist of the mirror).

## Caveats

- GitLab does not concatenate arrays across includes: the component redeclares the `before_script` of both jobs, referencing the template's own (`.dotnet-env-base` for `dotnet-build`, `.dotnet-base` for `dotnet-semgrep`), then appends the download. The content of those hidden jobs follows the template automatically; but if the template changes which hidden job they reference, or adds a line to their `before_script`, the component must follow.
- If the download fails, the job fails: there is no fallback to gitlab.com.
