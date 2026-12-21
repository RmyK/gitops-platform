# bootstrap-cluster

Ansible bootstrap of the **workload clusters** (qual, prod) that run the application, so that the DevOps hub's ArgoCD can deploy to them. One playbook, one inventory per cluster. Three independent parts, selected by tag:

| Tag | What it creates | Namespace(s) |
|---|---|---|
| `rbac` | `ServiceAccount` `argocd-manager` + its long-lived token `argocd-manager-token` | `cluster_sa_namespace` (`rbac-automation`) |
| `rbac` | `Role` `argocd-deployer` + `RoleBinding` `argocd-deployer-binding` | each namespace of `cluster_namespaces` |
| `registry` | `Secret` `gitlab-registry-creds` (type `dockerconfigjson`) to pull images from the GitLab registry | one per entry of `registry_pull_secrets` |
| `monitoring` | `Secret` `telemetry-auth` (type `basic-auth`): credentials of the Alloy agents towards the hub's telemetry entry point | `monitoring` |

Everything is namespaced: **nothing cluster-scoped is created**. These clusters are run by another team, which only grants admin rights scoped to our namespaces.

## Structure

```
playbook.yaml                                   calls the roles of the platform.cluster collection
requirements.yml                                pinned version of the collection
collections/                                    installed collections, NOT committed (.gitignore)
inventories/
  qual/
    hosts.yaml                                  local execution
    group_vars/all.yaml                         kubectl context, namespaces, committed
    secrets/registry_pull_secrets.yaml.example  template of the GitLab deploy tokens, committed
    secrets/registry_pull_secrets.yaml          real deploy tokens in clear text, NOT committed (.gitignore)
    secrets/monitoring.yaml.example             template of the telemetry password, committed
    secrets/monitoring.yaml                     real password in clear text, NOT committed (.gitignore)
  prod/                                         same layout
```

Variables of `inventories/<cluster>/group_vars/all.yaml`:

- `cluster_name`: name of the cluster, used as the telemetry tenant on the hub side.
- `cluster_context`: kubectl context pointing to the cluster (`kubectl config get-contexts`).
- `cluster_namespaces`: namespaces where ArgoCD deploys. Each one gets a `Role` and a `RoleBinding`.
- `cluster_sa_namespace`: namespace dedicated to CI/CD identities (`rbac-automation`), holding the `argocd-manager` `ServiceAccount` and its token. The `Role` grants read access to Secrets in every namespace of `cluster_namespaces`: storing the token in one of them would let anyone who can read Secrets in `dev-shop` get the token, and with it access to `rec`. The dedicated namespace prevents that.

The inventory picks the cluster: the playbook prints the target cluster and context before anything is written.

## Shared collection

The logic lives in the `platform.cluster` collection ([ansible-cluster](../ansible-cluster)). This repository only keeps the inventories, the variables and the playbook.

Ansible does not download the collection on its own: install it into `collections/` (ignored by git), at the version pinned in `requirements.yml`, after a `git clone` and after every `git pull` that changes `requirements.yml`:

```bash
ansible-galaxy collection install -r requirements.yml -p collections --force
```

- `-p collections` installs into this repository. Without it, the collection would go to `~/.ansible/collections`, shared by every project: two bootstraps could no longer use different versions.
- `--force` replaces the installed version. Without it, the old version is kept.

If the install is forgotten after a version change, the playbook stops at its first task, before touching the cluster, and prints the command to run.

| Error | Cause | Fix |
|---|---|---|
| `The role 'platform.cluster.argocd_rbac' was not found` | Collection not installed | Run the install above |
| `Collection platform.cluster: version X, requirements.yml asks for Y` | Installed version differs from `requirements.yml`, or collection missing from `collections/` | Run the install above |
| `Permission denied (publickey)` during the install | No SSH key accepted by GitLab in this environment (WSL has its own keys, separate from Windows') | Add an SSH key in this environment and register it in GitLab |

A new version of the collection is validated on qual first: bump `requirements.yml`, run the playbook against qual, then against prod.

## Namespaces

All created beforehand by the cluster administrators, none by this playbook.

| Namespace | Cluster | Purpose |
|---|---|---|
| `dev-shop` | qual | Application, dev |
| `rec-shop-blue` / `rec-shop-green` | qual | Application, acceptance, blue and green slots |
| `prod-shop-blue` / `prod-shop-green` | prod | Application, production, blue and green slots |
| `monitoring` | both | Telemetry agents (Alloy) sending to the hub's monitoring stack |
| `rbac-automation` | both | CI/CD identities (`argocd-manager` and its token), no application |

## Prerequisites

- Every namespace (`cluster_sa_namespace` and those of `cluster_namespaces`) must already exist: creating one is a cluster-scoped action, outside our rights.
- **Admin rights scoped to each of these namespaces** (built-in `admin` ClusterRole, bound through a `RoleBinding` by the cluster administrators), not cluster-admin. Without them, the `rbac` tag fails when creating the `Role`/`RoleBinding` (Kubernetes' escalation check forbids granting more rights than one holds), and the `registry` tag fails when creating the `Secret`s.
- Python module `kubernetes`, and the collection installed (see above).

Check the rights before running the playbook, with a real server-side dry-run (`kubectl auth can-i` alone is not reliable with aggregated roles):

```bash
kubectl --context qual create serviceaccount test-sa -n rbac-automation --dry-run=server
for ns in dev-shop rec-shop-blue rec-shop-green monitoring; do
  kubectl --context qual create rolebinding test-rb -n "$ns" --clusterrole=view --user=test --dry-run=server
  kubectl --context qual create secret generic test-secret -n "$ns" --dry-run=server
done
```

## RBAC part (tag `rbac`)

Creates the identity used by ArgoCD (`ServiceAccount` `argocd-manager`, in `cluster_sa_namespace`) and grants it deployment rights in each namespace of `cluster_namespaces`: each namespace gets the same `Role` `argocd-deployer` and a `RoleBinding` to the ServiceAccount (a `RoleBinding` can reference a ServiceAccount from another namespace).

The playbook also creates the Secret `argocd-manager-token` (type `kubernetes.io/service-account-token`) in `cluster_sa_namespace`. Kubernetes fills it with a **non-expiring** token, used by ArgoCD to reach the cluster. The token is valid as long as the Secret exists: to revoke it, delete the Secret. The next run recreates a new one, to be reported on the ArgoCD side.

The `Role` grants:

- **broad read** (`get`/`list`/`watch` on everything): needed by the ArgoCD cache;
- **restricted write** (`create`/`update`/`patch`/`delete`) on the kinds actually managed: `services`, `configmaps`, `secrets`, `serviceaccounts`, `persistentvolumeclaims`, `pods` (+ `log`/`exec`/`attach`), `deployments`, `replicasets`, `statefulsets`, `daemonsets`, `ingresses`, `roles`, `rolebindings`.

Always dry-run before the real run:
```bash
ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags rbac --check --diff
ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags rbac
```

## Registry part (tag `registry`)

Creates the Secret `gitlab-registry-creds` in each namespace listed in `registry_pull_secrets`, which must belong to `cluster_namespaces`. The [helm-microservice](../helm-microservice) chart references it in `imagePullSecrets`.

Deploy tokens are **never generated by the playbook**: one token per namespace, scope `read_registry`, created by hand in GitLab (*Group > Settings > Repository > Deploy tokens*). One token per namespace means a leaked token can be revoked without touching the other environments.

1. Copy the template and fill in the values:
   ```bash
   cp inventories/qual/secrets/registry_pull_secrets.yaml.example inventories/qual/secrets/registry_pull_secrets.yaml
   ```
   The tokens are stored **in clear text** (no Ansible Vault): the file is ignored by `.gitignore` and must **never be committed**. To double-check, `git check-ignore -v inventories/qual/secrets/registry_pull_secrets.yaml` must print the rule that ignores it.
2. Dry-run, then the real run:
   ```bash
   ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags registry --check --diff
   ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags registry
   ```

The file is only loaded by the tasks of the `registry` tag: the `rbac` tag works without it. The `registry` tag fails with an explicit message, before touching the cluster, if the file is missing, if it names a namespace outside `cluster_namespaces` (a file copied from the other cluster, for instance), or if a `CHANGEME` value is left.

## Monitoring part (tag `monitoring`)

Creates the Secret `telemetry-auth` (type `kubernetes.io/basic-auth`, keys `username` and `password`) in `monitoring`. The cluster's Alloy agents use it to send metrics, logs and traces to `https://telemetry.devops.example.com` (hub).

- `username`: `cluster_name`. On the hub side it becomes the tenant: data lands in the `qual` or `prod` tenant.
- `password`: `telemetry_password`, **identical** to `telemetry_<cluster>_password` in [bootstrap-hub](../bootstrap-hub) (the hub only keeps its bcrypt hash).

1. Copy the template and fill in the value:
   ```bash
   cp inventories/qual/secrets/monitoring.yaml.example inventories/qual/secrets/monitoring.yaml
   ```
2. Dry-run, then the real run:
   ```bash
   ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags monitoring --check --diff
   ansible-playbook -i inventories/qual/hosts.yaml playbook.yaml --tags monitoring
   ```

Missing file, empty value or `CHANGEME`: the playbook stops with an explicit message, before touching the cluster.

Changing the password: edit both files, run `--tags monitoring` here and in `bootstrap-hub`, then restart the cluster's Alloy agents. In between, sending is refused (`401`).

## After the bootstrap: credentials for ArgoCD

These 3 values go into `bootstrap-hub/group_vars/<cluster>-secret.yaml` (never committed), so that the hub can register this cluster in ArgoCD.

**1. API URL** (`<cluster>_api_url`):
```bash
kubectl --context qual config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}'
```

**2. ServiceAccount token** (`<cluster>_bearer_token`): the non-expiring token of the Secret `argocd-manager-token`, created by the `rbac` tag:
```bash
kubectl --context qual get secret argocd-manager-token -n rbac-automation -o jsonpath='{.data.token}' | base64 -d
```

**3. Cluster CA certificate** (`<cluster>_ca_data`), already base64, to copy as is:
```bash
kubectl --context qual config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}'
```

Then, **from the `bootstrap-hub` repository**:
```bash
ansible-playbook config-playbook.yaml --tags clusters --check --diff
ansible-playbook config-playbook.yaml --tags clusters
```

## Difference with `bootstrap-hub`

No cluster-scoped resource here (no `Namespace`, no `ClusterRole`, no `ClusterRoleBinding`): these clusters only let us create namespaced objects. The whole RBAC logic (broad read for the ArgoCD cache, write restricted to the managed kinds, same logic as `hub-deployer` on the hub) fits in one `Role`, duplicated in each namespace.
