# Backups

All manifests are in `manifests/backups/`: one CronJob per tool, writing to a dedicated PVC on the NFS StorageClass. That NFS share is itself backed up every night by the storage team, with its own retention: the actual history goes beyond the files kept here.

| Tool | CronJob (namespace) | Time (UTC) | Content | Kept | PVC |
|---|---|---|---|---|---|
| OpenBao | `openbao-snapshot` (`openbao`) | 02:00 | `bao operator raft snapshot save` | 14 | `openbao-snapshots` (5 Gi) |
| SonarQube | `sonarqube-pgdump` (`sonarqube`) | 02:20 | `pg_dump` of the Postgres database | 3 | `sonarqube-pgdump` (10 Gi) |
| Flagsmith | `flagsmith-pgdump` (`flagsmith`) | 02:40 | `pg_dump` of the Postgres database | 14 | `flagsmith-pgdump` (2 Gi) |

Retention chosen by what a mistake costs and how long it takes to notice: SonarQube holds no production state (see [sonarqube.md](sonarqube.md)), while a mistake on a flag or a secret can go unnoticed for days (2 weeks cover a week of holidays).

## Why a dump and not the storage array's backup

The array's nightly backup copies files: on a Postgres being written to, it does not give a consistent copy. Only `pg_dump` (or a Raft snapshot for OpenBao) does.

## Shared mechanics

The three jobs follow the same script:

1. delete any `.tmp` left by a previous failure;
2. write the backup to `<name>-<date>.<ext>.tmp`;
3. check it: `pg_restore --list` reads the whole archive back (Postgres), non-empty file (OpenBao);
4. rename it, dropping `.tmp`;
5. rotation: keep the last `KEEP` files (CronJob environment variable), delete the others.

Two rules not to break when changing the script:

- **rotation by count, never by age**: if the job fails for a week, a rotation by age would delete the last good backups. By count, the last `KEEP` successful ones stay;
- **rotation only after a successful backup** (`set -e`, and the `.tmp` renamed before the rotation): a failed or truncated dump never pushes a good one out.

CronJob settings:

- `restartPolicy: Never` and `backoffLimit: 2`: each attempt gets its own pod, kept with its logs (with `OnFailure`, the container restarts in the same pod and the logs of previous attempts are lost);
- `failedJobsHistoryLimit: 3`: with 1, each failure erased the trace of the previous one, and weeks of snapshot failures were reduced to a single visible job;
- `concurrencyPolicy: Forbid`: two concurrent runs would step on each other's `.tmp` and rotation;
- `activeDeadlineSeconds`: a stuck NFS mount (`hard`) does not leave a job hanging forever.

The three jobs meet the `restricted` Pod Security level: `runAsNonRoot`, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`, no capability, read-only root filesystem. Only `/backups` (or `/snapshots`) and, for the `pg_dump`s, a `/tmp` `emptyDir` are writable. A job failing on `Read-only file system` is writing somewhere else: add an `emptyDir` there rather than lifting `readOnlyRootFilesystem`. Postgres pods run as `999`: on this NFS, root shows up as `4294967294` (see [flagsmith.md](flagsmith.md#nfs-storage)), a numeric UID does not.

`pg_dump` has the same major version as the server (`postgres:16`): it refuses to dump a server newer than itself, so both images are bumped together.

Network access: each job carries a label (`app: <tool>-pgdump`) allowed on its database's port `5432`, see [network-policies.md](network-policies.md). The OpenBao snapshot goes through the existing same-namespace rule.

After the first sync, switch the PVCs' volumes to `Retain` with [`scripts/retain-nfs-pvs.sh`](../scripts/retain-nfs-pvs.sh) `--apply`, like every NFS volume of the hub.

## Monitoring the backups

ArgoCD does not watch CronJob runs: a failed job does not change the Application's status. That is how the OpenBao snapshot once failed silently for weeks (expired token). The backups are therefore covered by alerts (`monitoring-content/rules/mimir/hub/backups.yaml`) and a dashboard (Grafana, folder Hub, "Hub backups"):

| Alert | Fires when |
|---|---|
| `BackupOverdue` | no success for more than 26 h |
| `BackupNeverSucceeded` | a CronJob has existed for 26 h without a single success |
| `BackupJobFailed` | a job started within the last 26 h failed (early signal) |
| `BackupSuspended` | the CronJob is suspended for more than an hour |
| `BackupMissing` | the CronJob no longer exists (deleted or renamed) |

## Checking by hand

```bash
kubectl get cronjob -A | grep -E 'pgdump|snapshot'     # LAST SCHEDULE
kubectl get jobs -n <namespace>                          # Complete / Failed
kubectl logs -n <namespace> job/<job>                    # "OK: <file> (<size>)", then the deleted files
```

Running a backup by hand (same script, same PVC, same network access), before a risky operation for instance:

```bash
kubectl create job --from=cronjob/<cronjob> <cronjob>-manual -n <namespace>
kubectl logs -n <namespace> -l job-name=<cronjob>-manual -f
kubectl delete job <cronjob>-manual -n <namespace>
```

## Testing a dump without touching the database

Restore the dump into a throwaway Postgres (temporary pod, data in an `emptyDir`), then compare its content with the real database, table by table. Nothing touches the application or its database. Done for both databases, with no difference: a few hundred KB and 1 s for Flagsmith; ~300 MB and 20 s for SonarQube.

Example for Flagsmith. For SonarQube: replace `flagsmith` with `sonarqube` everywhere, and in the throwaway pod limit the `emptyDir` (`sizeLimit: 5Gi`) and give the container memory (`requests` 512Mi, `limits` 1Gi). The restored database is slightly smaller than the original: it starts without the dead space left by updates and deletes, which is normal.

1. **Fresh dump**, for a fair comparison:

   ```bash
   kubectl create job --from=cronjob/flagsmith-pgdump restore-test -n flagsmith
   kubectl wait --for=condition=complete job/restore-test -n flagsmith --timeout=180s
   kubectl delete job restore-test -n flagsmith
   ```

2. **Throwaway Postgres**, mounting the dumps read-only:

   ```bash
   kubectl apply -f - <<'YAML'
   apiVersion: v1
   kind: Pod
   metadata: { name: restore-test, namespace: flagsmith }
   spec:
     restartPolicy: Never
     securityContext: { runAsUser: 999, runAsGroup: 999 }
     containers:
       - name: postgres
         image: postgres:16
         env:
           # Subdirectory required: the emptyDir belongs to root, initdb (as 999) cannot change its permissions
           - { name: PGDATA, value: /var/lib/postgresql/data/pgdata }
           - { name: POSTGRES_USER, value: flagsmith }
           - { name: POSTGRES_DB, value: flagsmith }
           # Throwaway database, only reachable from the pod (the namespace's default-deny-ingress)
           - { name: POSTGRES_HOST_AUTH_METHOD, value: trust }
         volumeMounts:
           - { name: data, mountPath: /var/lib/postgresql/data }
           - { name: backups, mountPath: /backups, readOnly: true }
     volumes:
       - name: data
         emptyDir: {}
       - name: backups
         persistentVolumeClaim: { claimName: flagsmith-pgdump, readOnly: true }
   YAML
   kubectl wait --for=condition=Ready pod/restore-test -n flagsmith --timeout=120s
   kubectl logs -n flagsmith restore-test | grep "init process complete"   # wait for this line before restoring
   ```

3. **Restore the last dump**: `--exit-on-error` stops at the first error, instead of going on and only summarising at the end.

   ```bash
   kubectl exec -n flagsmith restore-test -- bash -c \
     'f=$(ls -1 /backups/flagsmith-*.dump | sort -r | head -1); echo "$f"; pg_restore --exit-on-error --no-owner -U flagsmith -d flagsmith "$f" && echo RESTORE OK'
   ```

4. **Compare with the real database**: exact row count of every table, on both sides.

   ```bash
   Q="select table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]::text from information_schema.tables where table_schema='public' and table_type='BASE TABLE' order by 1"
   kubectl exec -n flagsmith restore-test           -- psql -U flagsmith -d flagsmith -Atc "$Q" > restored.txt
   kubectl exec -n flagsmith flagsmith-postgresql-0 -- psql -U flagsmith -d flagsmith -Atc "$Q" > production.txt
   diff production.txt restored.txt && echo "IDENTICAL ($(wc -l < production.txt) tables)"
   ```

   A difference can only come from a table written between the dump and the comparison (sessions, access logs, audit): hence the fresh dump at step 1.

5. **Clean up**: `kubectl delete pod restore-test -n flagsmith`, then `rm restored.txt production.txt`.

This test proves that the dump is complete and restorable. It does not rehearse the procedure below (application stopped, restore over the real database).

## Restoring a Postgres database

Example for Flagsmith (SonarQube: replace `flagsmith` with `sonarqube` everywhere). The restore pod carries the dump job's label: that is what allows it to reach the database.

1. **Stop the application**, so nothing writes during the restore. ArgoCD (`selfHeal`) would put the replicas back at once: first turn off the Application's auto-sync, then `kubectl scale deploy -n flagsmith --all --replicas=0`. The Postgres pods belong to a StatefulSet and are not affected.

2. **Start a pod mounting the dumps PVC**:

   ```bash
   kubectl apply -f - <<'YAML'
   apiVersion: v1
   kind: Pod
   metadata:
     name: pgrestore
     namespace: flagsmith
     labels:
       app: flagsmith-pgdump
   spec:
     securityContext: { runAsUser: 999, runAsGroup: 999 }
     containers:
       - name: pgrestore
         image: postgres:16
         command: ["sleep", "infinity"]
         env:
           - { name: PGHOST, value: flagsmith-postgresql }
           - { name: PGDATABASE, value: flagsmith }
           - { name: PGUSER, value: flagsmith }
           - name: PGPASSWORD
             valueFrom: { secretKeyRef: { name: flagsmith-postgresql-password, key: password } }
         volumeMounts: [{ name: backups, mountPath: /backups }]
     volumes:
       - name: backups
         persistentVolumeClaim: { claimName: flagsmith-pgdump }
   YAML
   ```

3. **Pick the dump and restore**:

   ```bash
   kubectl exec -n flagsmith pgrestore -- ls -l /backups
   kubectl exec -n flagsmith pgrestore -- pg_restore --clean --if-exists --no-owner --single-transaction --dbname=flagsmith /backups/flagsmith-<date>.dump
   ```

   `--clean --if-exists` drops the existing objects before recreating them; `--single-transaction` rolls everything back on error, leaving the database as it was.

4. **Clean up and restart**: `kubectl delete pod pgrestore -n flagsmith`, then turn the Application's auto-sync back on: ArgoCD puts the replicas back.

Restoring into a **new** database (migration to a new PVC, for instance): same procedure; the target being empty, `--clean` has nothing to drop.

## Restoring OpenBao

**Never run `snapshot restore` on the real cluster as a test**: it replaces all the data (secrets, policies, auth), with no way back.

The snapshot is encrypted with the cluster's keys: restoring it elsewhere gives access to nothing without **3 of the 5 unseal keys** (Shamir 5/3). A full restore always needs 3 key holders.

### Testing a snapshot on a throwaway instance

Run end to end before a risky operation on OpenBao (a storage migration, for instance): snapshot restored, instance resealed in Shamir 5/3, unsealed by 3 holders with their real keys, login with an admin token, secrets, auth methods and policies as expected. It is also the only way to check that the key holders still have valid keys.

The instance is isolated by construction: it only listens on `127.0.0.1` (unreachable over the network), carries no `app.kubernetes.io/*` label (the `openbao*` Services select them and would send it traffic), and holds no token of the real cluster.

1. **Start the instance**, mounting the snapshots read-only. `restartPolicy: Always` is required: step 4 restarts the process, and the `emptyDir` (the restored data) only survives a container restart, not a pod restart.

   ```bash
   kubectl apply -f - <<'YAML'
   apiVersion: v1
   kind: Pod
   metadata:
     name: openbao-restore-test
     namespace: openbao
     # Above all NOT the chart's app.kubernetes.io/* labels
     labels: { app: openbao-restore-test }
   spec:
     restartPolicy: Always
     automountServiceAccountToken: false
     securityContext: { runAsNonRoot: true, runAsUser: 100, runAsGroup: 1000, seccompProfile: { type: RuntimeDefault } }
     containers:
       - name: bao
         image: openbao/openbao:2.6.1
         securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } }
         env:
           - { name: BAO_ADDR, value: "http://127.0.0.1:8200" }
         command: ["sh", "-c"]
         args:
           - |
             mkdir -p /data/raft
             cat > /tmp/config.hcl <<'HCL'
             storage "raft" {
               path    = "/data/raft"
               node_id = "restore-test"
             }
             listener "tcp" {
               address         = "127.0.0.1:8200"
               cluster_address = "127.0.0.1:8201"
               tls_disable     = true
             }
             api_addr      = "http://127.0.0.1:8200"
             cluster_addr  = "http://127.0.0.1:8201"
             disable_mlock = true
             HCL
             exec bao server -config=/tmp/config.hcl
         volumeMounts:
           - { name: data, mountPath: /data }
           - { name: snapshots, mountPath: /snapshots, readOnly: true }
     volumes:
       - name: data
         emptyDir: { sizeLimit: 1Gi }
       - name: snapshots
         persistentVolumeClaim: { claimName: openbao-snapshots, readOnly: true }
   YAML
   kubectl wait --for=condition=Ready pod/openbao-restore-test -n openbao --timeout=120s
   ```

2. **Initialise the instance with throwaway keys** (1 share) and unseal it: `snapshot restore` requires an initialised, unsealed instance, and a token. The throwaway keys stay in the pod, nothing is printed.

3. **Restore the last snapshot** with `-force` (mandatory: the snapshot comes from another cluster). Steps 2 and 3 in one command:

   ```bash
   kubectl exec -n openbao openbao-restore-test -- sh -c '
   set -e
   bao operator init -key-shares=1 -key-threshold=1 -format=json > /tmp/init.json
   J=$(tr -d "\n " < /tmp/init.json); rm -f /tmp/init.json
   bao operator unseal "$(echo "$J" | sed -n "s/.*\"unseal_keys_b64\":\[\"\([^\"]*\)\".*/\1/p")" > /dev/null
   export BAO_TOKEN=$(echo "$J" | sed -n "s/.*\"root_token\":\"\([^\"]*\)\".*/\1/p")
   f=$(ls -1 /snapshots/openbao-*.snap | sort -r | head -1); echo "snapshot: $f"
   bao operator raft snapshot restore -force "$f"'
   ```

   The `Error properly closing policy file: ... file already closed` message is a harmless CLI display bug. In the pod's logs: `restored user snapshot: index=<n>`, then `decryption failed` and `vault is sealed`. That is the expected result: the throwaway keys no longer decrypt data that is now the real cluster's.

4. **Restart the process**, so it reads the restored seal configuration (without a restart, `bao status` still shows the throwaway keys' one, kept in memory):

   ```bash
   kubectl exec -n openbao openbao-restore-test -- kill 1
   kubectl wait --for=condition=Ready pod/openbao-restore-test -n openbao --timeout=120s
   kubectl exec -n openbao openbao-restore-test -- bao status    # expected: Sealed true, Total Shares 5, Threshold 3
   ```

5. **Unseal with the real keys and check** (3 holders, one after the other, the key typed without echo):

   ```bash
   kubectl exec -it -n openbao openbao-restore-test -- bao operator unseal
   kubectl exec -it -n openbao openbao-restore-test -- sh
     bao login            # admin token of the real cluster
     bao secrets list     # same engines as production
     bao auth list        # kubernetes/ and jwt/ present
     bao policy list
   ```

6. **Delete the instance immediately**: once unsealed, it holds a full, readable copy of every secret.

   ```bash
   kubectl delete pod openbao-restore-test -n openbao
   ```

### Restoring for real

The procedure above validates the building blocks (snapshot readable, restore accepted, expected keys).

- **Existing cluster, data corrupted or deleted by mistake**: from the throwaway pod of step 1 without steps 2 to 4 (to mount the PVC), or after a `kubectl cp` of the snapshot to a workstation, `bao operator raft snapshot restore <file>` against `openbao-active`, **without** `-force`, with a root token. The leader replicates the restored data to the other two nodes. The cluster stays unsealed: same keys.
- **Cluster rebuilt from scratch** (new chart install, `bao operator init`): same command **with** `-force`, then restart the pods and unseal each node with the **old** keys, those of the snapshot. The keys and root token generated by the new `init` become useless.
