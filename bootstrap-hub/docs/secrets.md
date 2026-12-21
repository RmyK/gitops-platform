# Secret files (never committed)

These files live in `group_vars/`, next to `all.yml`. They are excluded by `.gitignore` (pattern `*secret*.yaml`): none is committed. Each one has a committed template, `<name>.yaml.example`, to copy without the suffix and fill in locally.

`config-playbook.yaml` reads every `group_vars/*-secret.yaml` file once, at the start, whatever the tags. Three rules follow:

- As long as a file is missing, or a value is empty, `CHANGEME` or still a `<placeholder>`, the secret is considered unfilled: the task shows up as `skipping`, not as an error.
- A file with invalid YAML stops the whole playbook, even for an unrelated tag. The message names the file and the parser error, without printing its content.
- All files share the same namespace: a key must exist in one file only. Always quote values, a Secret does not accept numbers.

Tasks handling these values run under `no_log`: no value is printed, even with `-vvv`, and `--diff` shows nothing either. To check a Secret, read it on the cluster.

| File | Tag | Secrets created |
|---|---|---|
| `qual-secret.yaml`, `prod-secret.yaml` | `clusters` | ArgoCD cluster Secrets `qual`, `prod` |
| `argocd-gitlab-auth-secret.yaml` | `argocd-dex` | `argocd-dex-gitlab` |
| `argocd-image-updater-secret.yaml` | `image-updater` | `gitlab-registry-image-updater`, `gitops-apps-image-updater` |
| `gitlab-runner-secret.yaml` | `gitlab-runner` | `gitlab-runner-token` |
| `sonarqube-secret.yaml` | `sonarqube` | `sonarqube-monitoring-passcode`, `sonarqube-postgresql-password` |
| `flagsmith-secret.yaml` | `flagsmith` | `flagsmith-postgresql-password`, `flagsmith-database-url`, `flagsmith-api-secret-key` |
| `monitoring-secret.yaml` | `monitoring` | `mimir-s3`, `loki-s3`, `tempo-s3`, `grafana-admin`, `grafana-gitlab-oauth`, `telemetry-auth` |

---

## Workload clusters (`qual-secret.yaml`, `prod-secret.yaml`)

API URL, ServiceAccount token and CA of each workload cluster, once its `argocd-manager` ServiceAccount exists. How to fetch them: [bootstrap-cluster README](../../bootstrap-cluster/README.md#after-the-bootstrap-credentials-for-argocd).

These values describe the workload cluster, but the Secret carrying them is created on the **hub** (namespace `argocd`). The playbook never connects to the workload cluster: it only drops on the hub the credentials ArgoCD will then use. The allowed namespaces come from `qual_namespaces` / `prod_namespaces` (`group_vars/all.yml`).

## ArgoCD Image Updater (`argocd-image-updater-secret.yaml`)

Two distinct accounts, two Secrets (see [image-updater.md](image-updater.md)):

- **registry**: GitLab, *Group > Settings > Repository > Deploy tokens*, scope `read_registry` only. The token only lists image tags; it can neither clone code nor push anything.
- **GitOps**: a **different** token, even if the username is the same: this one writes. GitLab, *Project gitops-apps > Settings > Access tokens*, scope `write_repository` only, on that project only.

The 4 values live in one file: a rotation happens in one place, with no risk of a username drifting from its token. For both accounts, the token is only shown once, at creation: if lost, revoke it and create a new one.

## Dex, GitLab connector (`argocd-gitlab-auth-secret.yaml`)

GitLab OAuth application used by Dex to log users into the ArgoCD UI. GitLab, *Group > Settings > Applications*:
- Redirect URI: `https://<argocd_ingress_host>/api/dex/callback`;
- Confidential: checked;
- scopes `read_user` and `openid` (plus `read_api` if GitLab groups drive the ArgoCD RBAC, which is the case here).

The Secret carries the label `app.kubernetes.io/part-of: argocd`: that is what lets the Dex config in `argocd-cm` reference it (`$argocd-dex-gitlab:clientID`). Without the label, ArgoCD does not resolve the reference and Dex starts without credentials.

## GitLab Runner (`gitlab-runner-secret.yaml`)

GitLab, *Group > Settings > CI/CD > Runners > New group runner*. Why the final Secret also holds an empty `runner-registration-token` key: [gitops-hub/docs/gitlab-runner.md](../../gitops-hub/docs/gitlab-runner.md).

## SonarQube (`sonarqube-secret.yaml`)

- `sonarqube_monitoring_passcode`: internal to the chart (system and monitoring endpoints), used nowhere else. CI pipelines use a user token instead, a separate mechanism. Generate once: `openssl rand -base64 32`.
- `sonarqube_postgresql_password`: password of the `sonarqube` user on the dedicated Postgres. Same command.

Postgres reads its password **only at the very first initialisation of the volume**. Changing the Secret later does **not** change the actual password in the database: it must also be changed with `psql`.

## Flagsmith (`flagsmith-secret.yaml`)

- `flagsmith_postgresql_password`: one value for two Secrets, `flagsmith-postgresql-password` (read by Postgres) and `flagsmith-database-url` (read by the API, whose chart only accepts the full URL). The playbook builds the URL itself, so the two cannot diverge. Generate in hex to keep the URL readable (the value is URL-encoded anyway): `openssl rand -hex 32`. Same first-initialisation pitfall as SonarQube.
- `flagsmith_api_secret_key`: Django `SECRET_KEY` of the API. `openssl rand -base64 48`.

## Monitoring, LGTM stack (`monitoring-secret.yaml`)

**S3 access**: one account per bucket, so a leaked key exposes one bucket only.

| Secret | Keys | Bucket |
|---|---|---|
| `mimir-s3` | `BLOCKS_ACCESS_KEY_ID`, `BLOCKS_SECRET_ACCESS_KEY` | `mimir-blocks` |
| `mimir-s3` | `RULER_ACCESS_KEY_ID`, `RULER_SECRET_ACCESS_KEY` | `mimir-ruler` |
| `mimir-s3` | `ALERTMANAGER_ACCESS_KEY_ID`, `ALERTMANAGER_SECRET_ACCESS_KEY` | `mimir-alertmanager` |
| `loki-s3` | `CHUNKS_ACCESS_KEY_ID`, `CHUNKS_SECRET_ACCESS_KEY` | `loki-chunks` |
| `loki-s3` | `RULER_ACCESS_KEY_ID`, `RULER_SECRET_ACCESS_KEY` | `loki-ruler` |
| `tempo-s3` | `TRACES_ACCESS_KEY_ID`, `TRACES_SECRET_ACCESS_KEY` | `tempo-traces` |

The three Secrets are independent: each is created as soon as all of its own values are filled in. Within one Secret it is all or nothing: as long as one Mimir account is missing, `mimir-s3` is not created at all, rather than created with an empty key that would make the component fail at startup.

**Grafana local admin** (`grafana-admin`, read through `admin.existingSecret`): the break-glass account, the only way into Grafana if GitLab is down. Without this Secret, the chart would generate a random password on every render, which ArgoCD would change on every sync. Grafana only reads it when creating the admin account in its database; its database being an `emptyDir`, a change is applied at the next Grafana restart.

**Grafana GitLab OAuth** (`grafana-gitlab-oauth`): keys named `GF_AUTH_GITLAB_CLIENT_ID` and `GF_AUTH_GITLAB_CLIENT_SECRET`, Grafana's own environment variables, so the chart injects the Secret as is (`envFromSecrets`) with no mapping to maintain. A separate GitLab application from Dex's, redirect URI `https://grafana.devops.example.com/login/gitlab`, scopes `openid`, `email`, `profile`. Grafana roles come from the same GitLab groups as ArgoCD (`hub-admins` → Admin, `hub-developers` → Editor, `hub-viewers` → Viewer), mapped in the Grafana values.

**Telemetry entry point** (`telemetry-auth`, key `users`): one line `<cluster>:<bcrypt hash>` per workload cluster listed in `telemetry_clusters`, read by the Traefik middleware that protects `telemetry.devops.example.com`.

- **The username becomes the tenant**: Traefik copies it into the `X-Scope-OrgID` header, so a cluster can only write to its own tenant.
- **The same password, in clear text, is needed on the workload cluster side**: `telemetry_password` in `bootstrap-cluster/inventories/<cluster>/secrets/monitoring.yaml`. Both must stay identical.
- The bcrypt salt is derived from the password: rerunning the playbook does not change the Secret, so ArgoCD and Traefik see no spurious change.
- A cluster whose password is not filled in is left out of the file; if none is filled in, the Secret is skipped.

## OpenBao snapshot (Kubernetes auth, tag `openbao`)

The Raft snapshot CronJob ([gitops-hub/manifests/backups](../../gitops-hub/manifests/backups)) authenticates to OpenBao with its own ServiceAccount through the Kubernetes auth. **No secret file, no long-lived token** to create, store or rotate: on every run, the pod presents its ServiceAccount token, OpenBao has it reviewed by the Kubernetes API, and returns an OpenBao token valid for 5 minutes.

The playbook asks for the root token at a hidden prompt; it is written nowhere, neither on disk nor in the output. It reads OpenBao's state first and only writes what is missing or different, then prints a one-line summary. In `--check`, write tasks always show up as `skipping`, needed or not (the `k8s_exec` module would otherwise really run them): the summary line is what counts.

What it applies, the manual equivalent:

```bash
bao auth enable kubernetes          # only if kubernetes/ is missing from "bao auth list"

bao write auth/kubernetes/config \
  kubernetes_host="https://kubernetes.default.svc:443"

bao write auth/kubernetes/role/openbao-snapshot \
  bound_service_account_names=openbao-snapshot \
  bound_service_account_namespaces=openbao \
  audience=openbao \
  token_policies=snapshot \
  token_no_default_policy=true \
  token_ttl=300 \
  token_max_ttl=600
```

- **Config**: no CA nor token as parameters. OpenBao runs in the cluster and uses its own ServiceAccount's to review the presented tokens, which `openbao-server-binding` (`system:auth-delegator`) allows (see [rbac-design.md](rbac-design.md)).
- **`audience=openbao`**: OpenBao only accepts a ServiceAccount token issued specifically for it. A token meant for the Kubernetes API is refused, and a token handed to OpenBao is useless elsewhere. The pod therefore mounts a projected token with this audience.
- **`token_policies=snapshot` and `token_no_default_policy=true`**: the resulting token can only read `sys/storage/raft/snapshot`.
- **TTLs in seconds**: the form OpenBao returns on read, which is what lets the playbook compare. A snapshot takes less than 10 seconds.

Prerequisites, created once by hand: the `snapshot` policy (`path "sys/storage/raft/snapshot" { capabilities = ["read"] }`), and port `8201` open between the Raft pods in the NetworkPolicy (otherwise a standby node cannot forward the request to the leader: `local node not active but active cluster node not found`).

---

## On error

If creating a Secret fails, the playbook stops on it: the following ones are not created. The last `fatal` line starts with `Task '...' failed:` and gives the error message. A `fatal` line just above says `censored`: that is `no_log` hiding the raw result, read the one below.

| Message | Likely cause | What to do |
|---|---|---|
| `namespaces "..." not found` | The namespace does not exist yet | Run `init-playbook.yaml --tags namespaces` |
| `... is forbidden` | The kubeconfig account lacks the right | Check with `kubectl auth can-i create secrets -n <namespace>` |
| `Invalid kube-config file. Expected object with name ...` | Unknown context | Compare `devops_cluster_context` with `kubectl config get-contexts` |
| `Max retries exceeded` or `Connection refused` | Cluster API unreachable | Check access with `kubectl get ns` |
| `passlib must be installed` | Missing Python dependency | `pipx inject ansible passlib bcrypt` |

After changing any of these files, dry-run first: it shows which tasks would be `changed` or `skipping`, never the values.

```bash
ansible-playbook config-playbook.yaml --tags <tag> --check
```
