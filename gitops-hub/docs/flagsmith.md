# Flagsmith (feature flags)

Feature flag service of the application (web front end and microservices), consumed through OpenFeature. One deployment on the hub, one project in the UI, and one Flagsmith environment per application environment (`dev`, `rec`, `prod`).

The flags themselves (creation, activation, per-customer overrides) are managed in the UI: they are data in the database, not GitOps.

## Chart version and keys

Chart `0.85.0`. The keys of `values/flagsmith-values.yaml` were checked against the `values.yaml` **and the templates** of this version, not only the documentation. What came out of it, to keep in mind on every bump:

- **`devPostgresql.enabled`**, not `postgresql.enabled`: `devPostgresql` is the alias of the Bitnami subchart, enabled by default. `postgresql.enabled: false` worked too, but only because the `condition` in `Chart.yaml` (`postgresql.enabled,devPostgresql.enabled`) takes the first key defined: a change of that condition would have deployed a second Postgres, on the default StorageClass.
- **`DJANGO_ALLOWED_HOSTS`** is hardcoded by the chart (`'*'`): do not add it to `api.extraEnv`, it would create two variables with the same name in the pod.
- **No `influxdb2` key** in this chart (it is `influxdbExternal`, disabled by default). Without InfluxDB, the chart sets `DISABLE_ANALYTICS_FEATURES` itself.
- **`frontend.apiProxy.enabled: true`** by default: the frontend also relays calls to `flagsmith-api` internally, hence the frontend → API rule in the NetworkPolicies.
- `api.extraEnv` also keeps the chart's default `ENABLE_ADMIN_ACCESS_USER_PASS: true` (Helm map merge): the Django admin (`/admin/`) accepts a local password. That route is not exposed by the `IngressRoute` (only `/api/` and `/health` go to the API).

To check a new version:
```bash
helm repo add flagsmith https://flagsmith.github.io/flagsmith-charts/
helm repo update
helm show values flagsmith/flagsmith --version <version>
```

## Prerequisites on the bootstrap-hub side (Ansible)

Like SonarQube, this repository creates neither the namespace nor the secrets:

- **Namespace `flagsmith`**: no particular Pod Security label, `baseline` is enough (unlike SonarQube).
- **`hub-deployer` RBAC**: a `RoleBinding` in `flagsmith`, like the other tools.
- **Secrets** (`config-playbook.yaml --tags flagsmith`):

| Secret | Key | Content |
|---|---|---|
| `flagsmith-postgresql-password` | `password` | Postgres password, random |
| `flagsmith-database-url` | `url` | `postgres://flagsmith:<same password>@flagsmith-postgresql:5432/flagsmith` |
| `flagsmith-api-secret-key` | `secret-key` | Django `SECRET_KEY`, random (50+ characters) |

The first two derive from the **same** password, generated once and injected into both by the playbook.

## PostgreSQL: dedicated StatefulSet, not the subchart

Same choice as SonarQube, for the same reasons (see [sonarqube.md](sonarqube.md)): `manifests/databases/flagsmith-postgresql.yaml`, headless Service, subchart disabled. The API connects through `databaseExternal.urlFromExistingSecret`, the chart only accepting the full URL, hence the extra `flagsmith-database-url` Secret.

Unlike SonarQube, this database holds **production** state (the `prod` flags). Backup: daily `pg_dump` at 2:40, 14 dumps kept (`CronJob flagsmith-pgdump`), see [backups.md](backups.md), restore included.

### NFS storage

Flagsmith was the first hub tool deployed straight on NFS (NetApp ONTAP through the Trident CSI driver), as a test before moving the other volumes. Accepted risks: active data and backups on the same storage array, and `reclaimPolicy: Delete` on the StorageClass.

Two adaptations in the StatefulSet, validated with a test pod on this StorageClass (NFS 4.2, `hard`, no `root_squash`):

- **`runAsUser: 999` / `runAsGroup: 999`** (the image's `postgres` user): on NFSv4, files owned by root show up as `4294967294` ("nobody", the nodes having no ID mapping service), while a numeric UID such as `999` maps correctly. Postgres checks at startup that it owns its data directory: it must create it itself, as `999`, rather than let the entrypoint do it as root.
- **`PGDATA=/var/lib/postgresql/data/pgdata`** instead of a `subPath`: `initdb` creates that subdirectory, with the right owner and `0700`.

**Right after the first sync**: switch the PV to `Retain`, otherwise a `kubectl delete pvc` (or deleting the namespace) destroys the volume and the data. [`scripts/retain-nfs-pvs.sh`](../scripts/retain-nfs-pvs.sh) does it for every NFS PV of the hub namespaces (dry-run by default, `--apply` to patch, safe to rerun):
```bash
scripts/retain-nfs-pvs.sh            # check
scripts/retain-nfs-pvs.sh --apply    # patch
```

The flip side: a `Retain` PV survives the deletion of its PVC (it goes `Released`) and the CSI driver no longer destroys the volume. To delete a volume on purpose: switch the PV back to `Delete` before deleting the PVC.

`volumeClaimTemplates` is immutable: changing StorageClass or size later means deleting the StatefulSet (`--cascade=orphan`) and migrating the data, never a mere commit.

## Exposure: one host, two Services

`manifests/routing/flagsmith-ingressroute.yaml` routes `flagsmith.devops.example.com`:

- `/api/` and `/health` to `flagsmith-api:8000`: the UI in the browser (`FLAGSMITH_API_URL` of the frontend) and the applications' SDKs;
- everything else to `flagsmith-frontend:8080` (UI).

Both go through the `ip-allowlist` middleware, like every hub UI.

Access from the applications: they run on the workload clusters, so they reach the API through the `IngressRoute`, hence through `ip-allowlist`. Adding the clusters' egress addresses to the shared middleware would also give the application pods network access to every hub UI (ArgoCD, OpenBao, SonarQube): a dedicated allowlist middleware, applied to the `/api/` route only, is the cleaner option.

## API configuration

- `ALLOW_REGISTRATION_WITHOUT_INVITE: "false"`: no open sign-up, accounts are created by invitation from the organisation.
  - **Do not use `PREVENT_SIGNUP`** instead: it blocks **every** sign-up, invited ones included. Symptom: the invitee reaches "Create an account to accept your invite", but creation fails with "Please check your details and try again", and the API answers `401 {"detail":"Authentication credentials were not provided."}` on `POST /api/v1/auth/users/` (Django REST Framework turns the refusal into a 401 for an anonymous visitor, hence a misleading message).
- `ALLOW_ADMIN_INITIATION_VIA_URL: "false"`: see [Admin account](#admin-account).
- `ENABLE_TELEMETRY: "false"`: no usage statistics sent to the vendor.
- `taskProcessor.enabled: false`: asynchronous tasks run in the API process, enough for this volume. To re-enable if the API slows down under load.

### SSE (real-time updates): not enabled

Without SSE, the SDKs poll the API at a regular interval: a flag change is applied at the SDK's next refresh (usually about a minute). With SSE, an extra service (`flagsmith-sse`) keeps a connection open with each SDK and pushes changes as they happen. It becomes worth it when a flag is used as a **kill switch** (seconds matter during an incident), or to **reduce the load on the API** with many polling instances.

To enable: `sse.enabled: true` **and** `hpa.sse.enabled: true` (together), a `/sse` route in the `IngressRoute`, a NetworkPolicy rule, and real-time mode in each application's SDK.

**Why `hpa.sse.enabled: false`**: the chart creates the SSE HPA by default (`hpa.sse.enabled: true`), even when SSE is disabled (the template only tests that value). The HPA then looks for a `flagsmith-sse` Deployment that does not exist, fails continuously (`FailedGetScale`), and ArgoCD shows the whole `flagsmith` Application `Degraded`, which would hide a real problem.

## Admin account

**No default account nor password.** On first install the database is empty: the first super-administrator is created by us, its password stored hashed in the database only, never in a configuration file, this repository or Ansible.

**Do not use the onboarding screen of the home page.** While the database is empty, the UI offers a "create an account then an organisation" flow: that is the public sign-up, refused without an invitation. Create the super-administrator with one of the methods below, log in, then create the organisation from the UI.

**Recommended: command line in the API pod.** No exposure window: `ALLOW_ADMIN_INITIATION_VIA_URL` stays `"false"` from the start, and the account is created by someone with cluster access. Email and password are asked interactively: nothing goes through Git, Ansible or the shell history.

```bash
kubectl exec -it -n flagsmith deploy/flagsmith-api -- python manage.py createsuperuser
```

**Alternative: initialisation URL.** With `ALLOW_ADMIN_INITIATION_VIA_URL: "true"`, `https://flagsmith.devops.example.com/api/v1/users/config/init/` shows a form creating the super-administrator, as long as none exists. Between deployment and account creation, anyone allowed by `ip-allowlist` could create it first: create it right after the first sync, then set the variable back to `"false"`.

- **Forgotten password**: without SMTP, the email reset does not work. Through the pod: `python manage.py changepassword <email>`.
- **Storage**: the super-administrator's password goes into the team's password manager. The hub's OpenBao is reserved for CI/CD secrets.
- **Other users**: invited from the organisation, each with their own account.

## Production applications must not depend on the hub

A hub outage must not change the application's behaviour in production. The Flagsmith provider is configured for **local evaluation** (environment server key): the SDK periodically downloads the full state of the environment and evaluates in memory. If Flagsmith becomes unreachable, the applications keep the last known state, and at worst the defaults from the code.

Environment keys are fetched from the UI and stored with the application secrets (application OpenBao, then a Kubernetes Secret), never in this repository.

## Official documentation

- [Flagsmith - Kubernetes / Helm](https://docs.flagsmith.com/deployment/hosting/kubernetes)
- [Flagsmith - API environment variables](https://docs.flagsmith.com/deployment/hosting/locally-api)
- [Flagsmith chart](https://github.com/Flagsmith/flagsmith-charts)
