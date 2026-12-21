# OpenBao (CI/CD secrets)

Deployed in HA (3 replicas, integrated Raft storage), with a strictly CI/CD scope: deployment credentials, registry and Sonar tokens. Application secrets live in a separate OpenBao, next to the applications on the workload clusters.

## CI/CD: native GitLab JWT auth, no static token

Each GitLab CI job authenticates with an OIDC token signed by GitLab itself (unique per run), verified directly by OpenBao: no secret shared between GitLab and OpenBao to manage, rotate, or leak. The job side is the [fetch-secrets](../../ci-components/docs/fetch-secrets.md) CI component.

### Enabled once, by hand (root token)

```bash
bao auth enable jwt
bao write auth/jwt/config \
  oidc_discovery_url="https://gitlab.example.com" \
  bound_issuer="https://gitlab.example.com"
bao secrets enable -path=secret kv-v2
```

### Two policies, two kinds of secrets

**`ci-cd-common`**: secrets shared by every project (registry, deployment credentials...), stored once, managed by hand.

```bash
bao policy write ci-cd-common - <<'HCL'
path "secret/data/common/*" {
  capabilities = ["read"]
}
HCL
```

**`ci-cd-project`**: secrets specific to each project (e.g. its SonarQube token). The path is **never** hardcoded: it is built dynamically from the actual GitLab path of the authenticating project (`project_path`, copied into the identity's metadata through `claim_mappings` at login). A project can only read its own secrets, and no policy ever needs editing when a project is added.

### `allow_slashes_in_identity_templates`

Since OpenBao 2.6.0 (GHSA-59w7-v8rr-pr4p, [PR #3401](https://github.com/openbao/openbao/pull/3401)), any value substituted into an ACL policy template (`{{identity.entity.aliases...}}`) containing a `/` is **rejected by default**, to prevent a malicious identity value from injecting an unexpected path into the policy.

Yet the `project_path` claim (e.g. `platform/shop-api`) naturally contains `/`: without the flag, the policy never resolves and silently denies everything (403, no explicit hint in the standard logs). The policy must be written with `allow_slashes_in_identity_templates=true`:

```bash
bao write sys/policies/acl/ci-cd-project \
  policy='path "secret/data/{{identity.entity.aliases.<jwt-accessor>.metadata.project_path}}/*" { capabilities = ["read"] }' \
  allow_slashes_in_identity_templates=true
```

This flag cannot be set through `bao policy write` (raw HCL only): it goes through `bao write sys/policies/acl/<name>`.

`<jwt-accessor>`: the identifier of the `jwt` backend, from `bao auth list` (it changes whenever the backend is re-enabled).

### The role tying everything together

```bash
bao write auth/jwt/role/ci-cd-platform - <<'JSON'
{
  "role_type": "jwt",
  "user_claim": "user_login",
  "bound_audiences": "https://openbao.devops.example.com",
  "bound_claims_type": "glob",
  "bound_claims": {
    "namespace_path": ["platform", "platform/*"]
  },
  "claim_mappings": {
    "project_path": "project_path"
  },
  "policies": ["ci-cd-common", "ci-cd-project"],
  "ttl": "10m"
}
JSON
```

- `bound_audiences` must match **exactly** the `aud` of the `id_tokens` block in the pipeline.
- `namespace_path` rather than `namespace_id`: `namespace_id` only covers projects directly in the group, never nested subgroups. A glob on the path catches everything, present and future, with no list to maintain.

### Secret layout

```
secret/common/registry
secret/common/deploy-<env>
secret/<gitlab-project-path>/<key>      e.g. secret/data/platform/shop-api/sonar-token, field "value"
```

```bash
bao kv put secret/common/registry username="..." password="..."
bao kv put secret/platform/shop-api/sonar-token value="..."
```

## Init and unseal: manual, on purpose

No auto-unseal (no KMS available). Shamir: 5 keys generated, threshold 3.

The point of Shamir is that **no single person** can gather the threshold: each key goes to a different trusted person, in their own password vault. Keys grouped in a single vault, under a single access, make the protection theoretical.

```bash
# Once
kubectl exec -it openbao-0 -n openbao -- bao operator init

# After a full restart of the 3 pods: each pod is unsealed individually, 3 different keys each
kubectl exec -it openbao-0 -n openbao -- bao operator unseal
kubectl exec -it openbao-1 -n openbao -- bao operator unseal
kubectl exec -it openbao-2 -n openbao -- bao operator unseal

# New set of keys (the old ones become invalid), e.g. when key holders change
kubectl exec -it openbao-0 -n openbao -- bao operator rekey -init -key-shares=5 -key-threshold=3
```

## `setNodeId: true`, unlike the chart's default

Each pod's Raft identifier is its name (`openbao-0`, `openbao-1`, `openbao-2`), not a random UUID. Harmless as long as a pod restarts on **its own existing volume**.

The real risk: if a volume is deleted and recreated, the new pod claims **the same Raft identifier** with no data at all. The Raft cluster may treat it as "the same node coming back" rather than a new node to rejoin cleanly.

**If an OpenBao volume must be recreated**: remove the old node from Raft **before** letting the pod restart.

```bash
bao operator raft remove-peer <node-id>
```

## RBAC: `system:auth-delegator`, a scoped exception in hub-cluster-access

The chart creates its own `ClusterRoleBinding` (`openbao-server-binding`) to `system:auth-delegator`, needed by the Kubernetes auth (OpenBao has ServiceAccount tokens reviewed by the API server). That required a dedicated ClusterRole on the hub (`hub-cluster-access`, separate from `hub-deployer`), bound cluster-wide: a namespaced `RoleBinding` can never grant rights on a cluster-scoped resource. The `bind` stays scoped by name to that one role (`resourceNames`), never `cluster-admin`. Full reasoning: [bootstrap-hub/docs/rbac-design.md](../../bootstrap-hub/docs/rbac-design.md).

## `injector.enabled: false`, on purpose

The agent injector (sidecar injected into annotated pods) is a cluster-wide mutating webhook with its own ClusterRoles, never used in this design: CI jobs read OpenBao through its API, not through sidecar injection.

## Daily snapshot to NFS

`manifests/backups/` holds a PVC (`openbao-snapshots`) and a CronJob (`openbao-snapshot`, daily at 2:00) running `bao operator raft snapshot save`. Rotation: the last 14 `openbao-<date>.snap` are kept. Shared backup mechanics (rotation, checks, manual run): [backups.md](backups.md).

**`BAO_ADDR` targets `openbao-active`, not `openbao`**: the `openbao` Service balances over the 3 pods, 2 of which are standby at any time. A snapshot run against a non-leader fails (`local node not active but active cluster node not found`): the CronJob failed about 2 times out of 3, apparently at random. `openbao-active` is the Service the chart keeps on the leader only: use it for any write or admin operation.

### Kubernetes auth, no stored token

The job authenticates with its own ServiceAccount (`openbao-snapshot`): on every run, it exchanges a ServiceAccount token issued by Kubernetes for a 5-minute OpenBao token (`bao write auth/kubernetes/login role=openbao-snapshot`). No secret to create, store or renew. OpenBao side: Ansible ([bootstrap-hub](../../bootstrap-hub/docs/secrets.md#openbao-snapshot-kubernetes-auth-tag-openbao), `--tags openbao`).

Two things not to break on this repository's side:

- **the ServiceAccount's name and namespace** are bound to the role: changing them means a `403` snapshot until the role is updated;
- **the audience**: the pod does not mount the ServiceAccount's default token (`automountServiceAccountToken: false`), but a token issued for the `openbao` audience only (`projected` volume). OpenBao refuses a token with another audience, and this one is useless against the Kubernetes API.

The pod meets the `restricted` Pod Security level (non-root as `100:1000`, the image's `openbao` user, `readOnlyRootFilesystem`, no capability).

**Why no more token.** The job first used a token stored in a Secret. A token cannot outlive the `max_lease_ttl` of the `token/` auth method (768 h by default, `bao read sys/auth/token/tune`): the requested `-ttl=8760h` had been silently capped at 32 days. The snapshot then failed for weeks (`403 permission denied`) with nothing to signal it: a failure only shows in the Job's logs, not in the ArgoCD UI, which does not watch CronJob runs. Hence the Kubernetes auth, and the backup alerts of [monitoring.md](monitoring.md).

## NFS storage

Raft volumes (`data-openbao-0/1/2`) on NFS, like Flagsmith and SonarQube (see [flagsmith.md](flagsmith.md#nfs-storage)).

- **2 Gi per node** for a few tens of MB of data. The StatefulSet's volume template is immutable: grow by patching each PVC.
- **`reclaimPolicy: Delete`** on this class: each new PV is switched to `Retain` with `scripts/retain-nfs-pvs.sh --apply`.
- **Permissions**: the CSI driver does not apply the pod's `fsGroup` on NFS (`fsGroupPolicy: ReadWriteOnceWithFSType`, NFS volumes have no filesystem type). The volume root is `0777`: OpenBao (UID 100) creates its files there without that `fsGroup`.
- **Accepted risk**: active data and snapshots on the same storage array. The snapshot still protects against a logical error (secret or policy deleted), less against losing the array.

### Migrating the storage without downtime

Used to move from a block StorageClass to NFS: about 30 minutes, the only interruption being the few seconds of the leader's `step-down`. Node by node, the Raft quorum holding with 2 nodes out of 3. Relies on `updateStrategy: OnDelete` (a pod is only recreated when deleted) and on the `setNodeId` rule above: `remove-peer` **before** letting a pod start on an empty volume.

**Prerequisites**: 3 key holders available for the whole window (each new node starts sealed and needs 3 keys), and an admin token (`list-peers`, `remove-peer`, `step-down`).

**Step 0: fresh snapshot.** `kubectl create job --from=cronjob/openbao-snapshot migration -n openbao`. The last-resort rollback point.

**Step 1: replace the StatefulSet without touching the pods** (auto-sync left on):

1. push the migration commit, then **wait** for the `openbao` Application to target it. Its sync fails on `spec: Forbidden` (immutable volume template): expected;
2. `kubectl delete sts openbao -n openbao --cascade=orphan`: the StatefulSet goes away, **the 3 pods keep running**;
3. ArgoCD recreates the StatefulSet with the new template and adopts the 3 existing pods; with `OnDelete`, none restarts.

**Step 2: one node at a time, followers first, leader last** (leader: `bao status`, `HA Mode active`):

| # | Action | Detail |
|---|---|---|
| a | Leader only: `bao operator step-down` | Leadership moves to an already migrated node. A few seconds of interruption. Then `bao login` on the **new** leader |
| b | `bao operator raft remove-peer openbao-N` | The node leaves the quorum. From here the cluster runs on 2 nodes: do not linger until f |
| c | `kubectl delete pvc data-openbao-N -n openbao --wait=false` | Deletion waits for the pod to stop. Old PV in `Retain`: the old volume is kept |
| d | `kubectl delete pod openbao-N -n openbao` | The StatefulSet recreates the pod with a new PVC on the new StorageClass |
| e | `kubectl exec -it -n openbao openbao-N -- bao operator unseal`, x3 | The node joins the cluster (`retry_join`) and receives the data from the leader |
| f | `bao operator raft list-peers`: 3 voters; same `Raft Committed Index` on the 3 pods | **Only move to the next node if so** |
| g | `scripts/retain-nfs-pvs.sh --apply` | The new PV goes `Retain` |

**Step 3: final checks.** `list-peers` (3 voters, one leader); a CI job reading a secret; a manual snapshot. Then **delete the admin token** that `bao login` stored in the leader's pod: `rm -f /home/openbao/.vault-token`.

**Rollback**: if a node does not come back, `remove-peer` the failed node, the other 2 keep going; retry, or recreate the node on its old volume (PV `Released`: remove its `claimRef` to bind it again). Last resort: restore the step 0 snapshot ([backups.md](backups.md#restoring-openbao)).

## UI exposure

`manifests/routing/openbao-ingressroute.yaml` exposes `openbao.devops.example.com`, behind the `ip-allowlist` middleware. The target Service is `openbao-ui`, not `openbao`: see [routing.md](routing.md).
