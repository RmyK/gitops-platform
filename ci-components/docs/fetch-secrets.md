# fetch-secrets

Reads secrets from OpenBao and exposes them to the next jobs through a dotenv artifact.

Source: [templates/fetch-secrets.yml](../templates/fetch-secrets.yml)

## Usage

```yaml
stages:
  - prepare
  - build

include:
  - component: $CI_SERVER_FQDN/<project-path>/fetch-secrets@<version>
    inputs:
      secret-keys: "sonar-token registry-password"

build:
  stage: build
  needs: [fetch-secrets]
  script:
    - echo "SONAR_TOKEN is available"  # from the dotenv artifact
```

The calling project must declare a `prepare` stage.

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `secret-keys` | yes | | Keys to read, space-separated. `sonar-token` becomes `SONAR_TOKEN`. |
| `openbao-path` | no | `$CI_PROJECT_PATH` | Path of the project in OpenBao, under `secret/data/`. |
| `openbao-url` | no | `http://openbao-active.openbao.svc.cluster.local:8200` | OpenBao URL. |
| `openbao-jwt-aud` | no | `https://openbao.devops.example.com` | Audience of the GitLab JWT expected by OpenBao. |
| `openbao-role` | no | `ci-cd-platform` | JWT role used to authenticate. |
| `image` | no | `alpine:3.22` | Image of the job. Must allow `apk add`. |

## How it works

1. GitLab issues a JWT (`id_tokens`, variable `OPENBAO_JWT`) with the `openbao-jwt-aud` audience.
2. The job logs in on `<openbao-url>/v1/auth/jwt/login` with the `openbao-role` role and gets an OpenBao token.
3. For each key of `secret-keys`, it reads `<openbao-url>/v1/secret/data/<openbao-path>/<key>` and takes the `value` field.
4. Each value is written to `secrets.env` under the key's name, uppercased, dashes replaced by underscores.
5. `secrets.env` is published as a `dotenv` artifact: the next jobs receive the variables automatically.

No static token is stored anywhere: the JWT is signed by GitLab, short-lived, and carries the project path, which the OpenBao policy uses to restrict each project to its own secrets (see [gitops-hub/docs/openbao.md](../../gitops-hub/docs/openbao.md)).

## OpenBao prerequisites

- The secret is stored in KV v2 under `secret/<openbao-path>/<key>` with a `value` field.
- The JWT role `openbao-role` accepts the configured audience and grants read access to the project's path.
- The runner can reach `openbao-url` (an in-cluster URL by default).

## Errors

| Message | Likely cause |
|---|---|
| `OpenBao authentication failed` | Unknown role, audience refused, or OpenBao unreachable. |
| `Reading secret <key> failed` | Missing secret, missing `value` field, or a policy without read access. |

## Caveats

- A job using `needs` must list `fetch-secrets` (without `artifacts: false`) to receive the variables.
- The values travel through a dotenv artifact: they are stored with the pipeline's artifacts for their retention period. Mask sensitive variables in the logs.
