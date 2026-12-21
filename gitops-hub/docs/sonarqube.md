# SonarQube

## Pod Security: namespace scoped to `privileged`

The SonarQube chart ships an init container (`init-sysctl`) that sets `vm.max_map_count` (needed by Elasticsearch, embedded in the SonarQube pod). It requires `securityContext.privileged: true`, refused by the cluster's default Pod Security level (`baseline`).

**Symptom when the label is missing**: the pod is never created, and `kubectl get events -n sonarqube` shows `violates PodSecurity "baseline:latest": privileged (container "init-sysctl" must not set securityContext.privileged=true)`.

**Fix**, scoped to this namespace only, never cluster-wide: the `pod-security.kubernetes.io/enforce=privileged` label, set by bootstrap-hub (`init-playbook.yaml`) where the namespace itself is created.

## The chart's fullname: `sonarqube-sonarqube`

Unlike the most common Helm convention (where the release name alone is used when it already matches the chart name), this chart always concatenates `<release>-<chart>`. The main Service/StatefulSet is therefore `sonarqube-sonarqube`: use it as is in the `IngressRoute` and anywhere else.

## PostgreSQL: dedicated StatefulSet, not the subchart

The SonarQube chart dropped its embedded PostgreSQL dependency in version `2026.1.0` and now defaults to an H2 database, documented by the vendor as for testing only.

A separate Postgres StatefulSet is deployed (`manifests/databases/sonarqube-postgresql.yaml`), one instance dedicated to the hub tools, rather than an operator such as CloudNativePG (one more component to own and operate for a single small database). SonarQube connects through `jdbcOverwrite`, the password coming from a separate Kubernetes Secret (`jdbcSecretName`/`jdbcSecretPasswordKey`, never `jdbcPassword` in clear text, deprecated by the chart).

The Service is headless (`clusterIP: None`): one replica, one consumer, no load balancing needed.

The `sonarqube-postgresql-password` Secret is read by Postgres **only at the first initialisation of the volume**. Changing it later does not change the actual password in the database: it must also be changed with `psql`.

Network isolation of the database (reachable only by the SonarQube pods and the backup job, not by the other pods of the namespace): see [network-policies.md](network-policies.md).

Backup: daily `pg_dump` at 2:20, 3 dumps kept (`CronJob sonarqube-pgdump`), see [backups.md](backups.md), restore included. Short retention: the database holds no production state. A loss would cost the analysis history, the issue triage (false positives, reviewed hotspots), the configuration (quality gates and profiles, users) and the CI tokens; the current state of the code is rebuilt by rerunning the analyses.

## NFS storage

| Volume | Content | Size | Irreplaceable? |
|---|---|---|---|
| `pgdata-sonarqube-postgresql-0` (Postgres StatefulSet) | the whole database: projects, analyses, issues, configuration, users, tokens | 10 Gi | yes, backed up by `pg_dump` |
| `sonarqube-sonarqube` (chart, `persistence`) | Elasticsearch indexes, caches | 5 Gi | no, rebuilt from the database at startup |

Postgres has the same NFS adaptations as Flagsmith's (see [flagsmith.md](flagsmith.md#nfs-storage)): `runAsUser: 999`, `PGDATA` in a subdirectory, no `subPath`. Elasticsearch on NFS is discouraged by the vendor: on a corrupted index (Elasticsearch errors in the logs), delete the content of `/opt/sonarqube/data/es8` and restart, SonarQube reindexes everything.

### Database size

Branches and merge requests weigh the most (`file_sources` keeps a copy of the code of every analysed branch). SonarQube deletes branches and MRs without a new analysis after 30 days: the database stabilises around 30 days of activity, then only grows with new projects. To check now and then:

```bash
kubectl exec -n sonarqube sonarqube-postgresql-0 -- psql -U sonarqube -d sonarqube -Atc "select pg_size_pretty(pg_database_size('sonarqube'))"
kubectl exec -n sonarqube sonarqube-postgresql-0 -- df -h /var/lib/postgresql/data
```

**Growing** (both StorageClasses allow expansion, without restart nor migration):

- **Postgres**: a StatefulSet's volume template is immutable, so patch the PVC directly. ArgoCD does not overwrite it (a StatefulSet's PVCs are not in Git). Report the new size in the manifest too, so a recreated volume starts at the right size:
  ```bash
  kubectl patch pvc pgdata-sonarqube-postgresql-0 -n sonarqube -p '{"spec":{"resources":{"requests":{"storage":"20Gi"}}}}'
  ```
- **SonarQube**: raise `persistence.size` in `values/sonarqube-values.yaml` and push, ArgoCD grows the PVC.

### Migrating the storage (StorageClass, template size, Postgres major version)

Used to move both volumes from block storage to NFS: about 25 minutes of downtime, then the issues are reindexed in the background. One cut for both volumes (CI analyses fail meanwhile: warn the teams). Principle:

- **Postgres**: dump, then restore into a new Postgres. The StatefulSet's volume is renamed (`data` → `pgdata`), so the new PVC gets another name and the old one stays intact, bound to its volume, for rollback;
- **SonarQube**: new empty volume, the index is rebuilt at startup.

| # | Step | Command / detail |
|---|---|---|
| 1 | Turn off auto-sync, **in this order**: `root-app`, `hub-manifests`, then the `hub-charts` ApplicationSet | See below. Turning off `sonarqube`'s or `hub-manifests`' directly does not hold: `root-app` and the ApplicationSet put it back at once |
| 2 | Stop SonarQube | `kubectl scale sts sonarqube-sonarqube -n sonarqube --replicas=0` |
| 3 | Dump | `kubectl create job --from=cronjob/sonarqube-pgdump migration -n sonarqube`, wait for `OK: <file> (<size>)` in the logs |
| 4 | Count the old database | Comparison query of [backups.md](backups.md#testing-a-dump-without-touching-the-database), output to `before.txt` (database frozen: SonarQube is stopped) |
| 5 | Delete the old Postgres StatefulSet | `kubectl delete sts sonarqube-postgresql -n sonarqube` (its `data-…` PVC is kept) |
| 6 | Delete the SonarQube PVC | `kubectl delete pvc sonarqube-sonarqube -n sonarqube` (`storageClassName` is immutable, ArgoCD recreates it at step 10) |
| 7 | Push the migration commit, **wait for ArgoCD to see it**, then turn auto-sync back on for `hub-manifests` only | Check `kubectl get application hub-manifests -n argocd -o jsonpath='{.status.sync.revision}'` = the new commit **before** turning auto-sync back on. Otherwise `selfHeal` immediately recreates the **old** StatefulSet on the old PVC. Then check it is the right pod: `id` = 999, `df` shows NFS |
| 8 | Restore | Restore pod of [backups.md](backups.md#restoring-a-postgres-database), `pg_restore --exit-on-error --single-transaction --no-owner` **naming the dump of step 3**, without `--clean`: the database is empty. Then `vacuumdb -U sonarqube -d sonarqube --analyze-only`: `pg_restore` does not compute the planner statistics |
| 9 | Compare | Same count into `after.txt`, `diff before.txt after.txt`: no difference expected |
| 10 | Check that the `sonarqube` Application targets the new commit, then turn auto-sync back on for `root-app` only | `root-app` puts everything else back to its Git state. SonarQube restarts on a new PVC |
| 11 | Check | Logs: `SonarQube is operational` (~3 min). Then background reindexing: CI analyses wait in the queue (a single worker in Community) until it ends. Progress: `select count(*) from project_branches where need_issue_sync` (0 = done). Run a real analysis from the CI |
| 12 | New volumes to `Retain` | `scripts/retain-nfs-pvs.sh --apply` |

```bash
# Step 1: turn off (root-app first, otherwise it puts the rest back)
kubectl patch application root-app -n argocd --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
kubectl patch application hub-manifests -n argocd --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'
kubectl patch applicationset hub-charts -n argocd --type json -p '[{"op":"remove","path":"/spec/template/spec/syncPolicy/automated"}]'

# Step 7: hub-manifests only
kubectl patch application hub-manifests -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'

# Step 10: root-app only, it puts the rest back
kubectl patch application root-app -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

**Rollback** (until the cleanup): `git revert` of the migration commit, delete the new StatefulSet, sync. The old StatefulSet takes back its intact PVC; SonarQube recreates its volume and reindexes. Analyses made in between are lost.

**Cleanup**, only after at least one successful CI analysis on the new database: the old PVs being `Retain`, switch each back to `Delete` before deleting its PVC, so the volume is actually destroyed.

## Community edition + branch plugin: 3 pieces that must stay aligned

The Community edition (`community.enabled: true`) only analyses the main branch natively. The pipelines need per-branch and per-merge-request analyses, hence the [community branch plugin](https://github.com/mc1arke/sonarqube-community-branch-plugin). It is not a mere plugin dropped in a folder: it must be loaded as a **Java agent** in both SonarQube processes, and it also replaces the web UI.

Three blocks of `values/sonarqube-values.yaml` carry the **same plugin version**, hardcoded each time:

1. `plugins.install`: the `.jar` downloaded into `extensions/plugins/`;
2. `sonarProperties`: `sonar.web.javaAdditionalOpts` and `sonar.ce.javaAdditionalOpts`, loading that `.jar` as `-javaagent` (`=web` for the web server, `=ce` for the Compute Engine, both needed);
3. `extraInitContainers.download-webapp`: fetches `sonarqube-webapp.zip` from the **same release** into an `emptyDir` mounted on `/opt/sonarqube/web`, replacing the original UI.

**On a plugin upgrade, the 3 occurrences change together.** A `.jar` version not matching the `-javaagent` path prevents SonarQube from starting; a `webapp.zip` from another version gives a UI inconsistent with the backend, with no clear error.

The init container uses `alpine` + `curl`/`unzip` and runs `chown -R 1000:0`: UID `1000` is SonarQube's, otherwise the extracted files are not readable by the process serving them.

This setup depends on a public GitHub URL reached at pod startup: a SonarQube pod restarting while GitHub is unreachable stays stuck on its init container.

## The monitoring passcode is not a CI/CD secret

`monitoringPasscodeSecretName`/`monitoringPasscodeSecretKey` reference a Secret internal to the chart (system/monitoring endpoints). It has **nothing to do** with pipeline authentication: pipelines use a user token generated in the SonarQube UI, stored in OpenBao (see [openbao.md](openbao.md)) and read by the `fetch-secrets` CI component.

## Exposure

`IngressRoute` in `manifests/routing/sonarqube-ingressroute.yaml`, `Certificate` in `manifests/certificates/`. Mind the Service name (`sonarqube-sonarqube`): see [routing.md](routing.md).

## Official documentation

- [SonarQube chart](https://github.com/SonarSource/helm-chart-sonarqube/tree/master/charts/sonarqube)
- [Community branch plugin](https://github.com/mc1arke/sonarqube-community-branch-plugin)
