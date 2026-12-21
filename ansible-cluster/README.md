# Ansible collection `platform.cluster`

Generic bootstrap roles for Kubernetes clusters, consumed by [bootstrap-cluster](../bootstrap-cluster) (one inventory per cluster: qual, prod).

The collection holds no cluster-specific value: the kubeconfig context, the namespaces and the secrets stay in the bootstrap repository. Every resource it creates is namespaced, so it works with namespace-scoped admin rights only.

## Usage

Declare the collection with a pinned version in the bootstrap's `requirements.yml`:

```yaml
---
collections:
  - name: git@gitlab.example.com:platform/shared/ansible-cluster.git
    type: git
    version: 1.0.0
```

Install it next to the playbook. `kubernetes.core` comes with it, as a dependency of the collection:

```bash
ansible-galaxy collection install -r requirements.yml -p collections --force
```

`--force` is needed to change version: without it, `ansible-galaxy` keeps the version already installed.

The Python module `kubernetes` must be available.

## Roles

| Role | What it creates |
|---|---|
| `platform.cluster.argocd_rbac` | A `ServiceAccount` and its long-lived token in the identity namespace, a `Role` and a `RoleBinding` in each deployment namespace |
| `platform.cluster.registry_pull_secrets` | A `dockerconfigjson` `Secret` in each namespace listed in the deploy tokens file |

Variables are validated at run time by each role's `meta/argument_specs.yml`.

### `argocd_rbac`

| Variable | Required | Default | Purpose |
|---|---|---|---|
| `argocd_rbac_context` | yes | | Kubeconfig context |
| `argocd_rbac_sa_namespace` | yes | | Namespace of the `ServiceAccount` and its token |
| `argocd_rbac_namespaces` | yes | | Namespaces ArgoCD deploys to |
| `argocd_rbac_service_account` | no | `argocd-manager` | Name of the `ServiceAccount` |
| `argocd_rbac_token_secret` | no | `argocd-manager-token` | Name of the token Secret |
| `argocd_rbac_role` | no | `argocd-deployer` | Name of the `Role` |
| `argocd_rbac_role_binding` | no | `argocd-deployer-binding` | Name of the `RoleBinding` |
| `argocd_rbac_role_rules` | no | see `defaults/main.yml` | Rules of the `Role` |

The token lives in a dedicated namespace, not in one of the deployment namespaces: the `Role` grants read access to Secrets there, so anyone able to read Secrets in `dev-shop` could otherwise get the token, and with it ArgoCD's access to every environment of the cluster.

### `registry_pull_secrets`

| Variable | Required | Default | Purpose |
|---|---|---|---|
| `registry_pull_secrets_context` | yes | | Kubeconfig context |
| `registry_pull_secrets_file` | yes | | Local, uncommitted deploy tokens file |
| `registry_pull_secrets_allowed_namespaces` | yes | | Namespaces allowed on this cluster |
| `registry_pull_secrets_secret_name` | no | `gitlab-registry-creds` | Name of the Secret |
| `registry_pull_secrets_server` | no | `registry.example.com` | Registry host |

The file defines a `registry_pull_secrets` list of `namespace`, `username` and `token` entries. The role fails before any write to the cluster if the file is missing, if a namespace is not allowed, or if a `CHANGEME` value is left.

## Secrets

Every task handling a secret runs with `no_log: true`, including the creation of the long-lived token: once Kubernetes has filled the Secret, the module output and the diff contain the token. Any new task of that kind must do the same.

## Releasing a version

1. Update `version` in `galaxy.yml` and `CHANGELOG.md`.
2. Tag `X.Y.Z`, no `v` prefix. The CI checks that the tag matches `galaxy.yml`, then creates the release.
3. Bump the version in `bootstrap-cluster/requirements.yml` and validate on qual.
4. Then roll the same version out to prod.

A major version signals a breaking change for calling playbooks: renamed variable, renamed resource, or reduced permissions.
