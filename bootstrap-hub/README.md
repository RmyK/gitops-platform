# bootstrap-hub

Ansible playbooks bootstrapping the **DevOps hub**: a Kubernetes cluster dedicated to the team's tooling (ArgoCD, OpenBao, SonarQube, Flagsmith, GitLab Runner, LGTM monitoring stack). They install what must exist *before* GitOps can take over, then the secrets the GitOps-managed tools need. Everything else is deployed by ArgoCD from [gitops-hub](../gitops-hub).

On this cluster we are `cluster-admin`. That is precisely why ArgoCD is **not**: its controller only gets the rights it needs, namespace by namespace (see [docs/rbac-design.md](docs/rbac-design.md)).

## Documentation

- [ArgoCD RBAC design: read cluster-wide, write per namespace](docs/rbac-design.md)
- [Why the chart's NetworkPolicies are disabled](docs/networkpolicy-argocd.md)
- [ArgoCD Image Updater](docs/image-updater.md)
- [Secret files, where each value comes from](docs/secrets.md)

## Prerequisites

- **Ansible control node**: Linux, or WSL2 on Windows (Ansible does not support Windows as a native control node).
- **Helm CLI**: required, the `kubernetes.core.helm` module calls it.
- **kubectl**: recommended, to run the manual checks (`--dry-run=server`) from the same environment.
- **Python**: `pip install kubernetes`.
- **passlib and bcrypt** in Ansible's Python environment, to hash the telemetry passwords (`config-playbook.yaml`, tag `monitoring`). With pipx: `pipx inject ansible passlib bcrypt`.
- **Collection**: `ansible-galaxy collection install -r requirements.yml`.

## Variables

In `group_vars/all.yml`:

To adapt for a new cluster:
- `devops_cluster_context`: kubectl context, as shown by `kubectl config get-contexts`. It is the only cluster these playbooks touch: every `kubernetes.core.k8s` and `kubernetes.core.helm` task gets it through `module_defaults`, none falls back to the current context. A `kubectl config use-context` pointing elsewhere changes nothing. To target another context without editing a file: `-e devops_cluster_context=other-name`.
- `argocd_ingress_host`, `argocd_tls_secret_name`: DNS name of the ArgoCD UI and its TLS Secret.
- `gitlab_url`, `registry_host`, `traefik_ingress_class`.
- `qual_namespaces`, `prod_namespaces`: namespaces each workload cluster lets ArgoCD manage, copied into the `namespaces` field of the cluster registration Secret.

Stable from one cluster to another:
- `argocd_chart_version`, `argocd_image_updater_chart_version`: always an exact version, never "latest".
- `devops_namespaces`: the 6 hub namespaces, with their labels. ArgoCD's `RoleBinding`s are generated from the same list: after adding one, run `--tags namespaces,rbac`.
- `openbao_service_account_name`: name of the OpenBao server's ServiceAccount. It is created by the OpenBao chart (deployed later by ArgoCD), not here. No task reads it: it is a written reference for reviewing the RBAC (the scoped `bind` in `hub-cluster-access`) and for manual operations.

Secrets live in separate, uncommitted files: `group_vars/*-secret.yaml`, one `.yaml.example` template each. See [docs/secrets.md](docs/secrets.md).

## Two playbooks, in this order

The bootstrap is split along a real boundary: what must exist **before** ArgoCD syncs anything (`init-playbook.yaml`), and what only works **after** the tools are actually deployed through GitOps (`config-playbook.yaml`). Two files rather than one playbook with tags, so the dependency is visible in the repository structure, not only in the documentation: `config-playbook.yaml` cannot be mistaken for a full bootstrap.

- **`init-playbook.yaml`**, organised by function, in execution order (each section depends on the previous ones): namespaces, RBAC, ArgoCD, Image Updater, IngressRoute of the UI. Strictly what ArgoCD needs, nothing more.
- **`config-playbook.yaml`**, organised by tool, one section per tag (secrets are independent from each other): workload cluster registration, Dex, Image Updater, GitLab Runner, SonarQube, Flagsmith, monitoring, and the OpenBao Kubernetes auth of the snapshot job.

The ArgoCD chart values are in `templates/argocd-values.yaml.j2`.

## Full procedure on a new cluster

```bash
# 1. Bring ArgoCD to life, with everything it needs
ansible-playbook init-playbook.yaml --check --diff
ansible-playbook init-playbook.yaml

# 2. Bootstrap the GitOps repository (once, see gitops-hub/README.md)
kubectl apply -f apps/appproject-sync.yaml   # in gitops-hub
kubectl apply -f root-app.yaml                # same

# 3. Wait for ArgoCD to sync the tools
kubectl get applications -n argocd -w

# 4. Once the tools are Synced/Healthy: their secrets, and the OpenBao Kubernetes auth
#    of the snapshot job (root token asked at a hidden prompt)
ansible-playbook config-playbook.yaml --check
ansible-playbook config-playbook.yaml
```

**Step 5, manual**: the GitLab JWT auth on OpenBao (backend `jwt`, CI/CD policies and role) is a set of `bao` commands run once with the root token, documented in [gitops-hub/docs/openbao.md](../gitops-hub/docs/openbao.md). Without it, both playbooks succeed, and no GitLab pipeline can read its secrets.

### Why step by step (tags) inside `init-playbook.yaml`

A global `--check` is not enough on an empty cluster: the RBAC and ArgoCD tasks depend on namespaces created by the previous tasks. In `--check` mode nothing is created, so the next task is validated against a cluster where the namespaces do not exist yet, and fails wrongly ("namespace not found").

If a global `--check --diff` fails that way, move forward block by block, dry-running each one once the previous is really applied:

```bash
ansible-playbook init-playbook.yaml --tags namespaces
ansible-playbook init-playbook.yaml --tags rbac --check --diff
ansible-playbook init-playbook.yaml --tags rbac
ansible-playbook init-playbook.yaml --tags argocd --check --diff
ansible-playbook init-playbook.yaml --tags argocd
```

### Tags

Run only what you are working on with `--tags <tag>`, or several comma-separated.

- `init-playbook.yaml`: `namespaces`, `sonarqube` and `monitoring` (namespaces with their Pod Security labels; `monitoring` also covers Alloy's ClusterRole), `rbac`, `argocd` (ArgoCD and Image Updater), `image-updater` (Image Updater only), `ingress`.
- `config-playbook.yaml`: `clusters`, `argocd-dex`, `image-updater`, `gitlab-runner`, `openbao`, `sonarqube`, `flagsmith`, `monitoring`. Secrets are loaded whatever the tags.

`image-updater`, `sonarqube` and `monitoring` exist in both playbooks: the deployment or the namespace on one side, the secrets on the other.

## What each playbook does

`init-playbook.yaml`:
- Creates the 6 hub namespaces (`argocd`, `openbao`, `sonarqube`, `monitoring`, `gitlab-runners`, `flagsmith`).
- Sets the Pod Security label `privileged` on `sonarqube` only (the chart's `init-sysctl` init container tunes kernel settings for Elasticsearch, and is rejected otherwise) and on `monitoring` (`alloy-logs` reads the logs from the nodes' disks). Scoped per namespace, never cluster-wide.
- Creates the `monitoring-alloy` ClusterRole and its binding: read access to pods, nodes, events and kubelet metrics, no Secrets, never `nodes/proxy`. Alloy itself is deployed by GitOps.
- Creates `hub-cluster-access` (cluster-wide read for the ArgoCD cache, plus two narrow writes) and `hub-deployer` (namespaced writes, one `RoleBinding` per hub namespace), then annotates the ArgoCD ClusterRoles so their scope is readable with `kubectl describe`.
- Deploys ArgoCD through Helm, with the chart's controller RBAC and NetworkPolicies disabled in favour of ours, and SSO through GitLab (Dex) mapped on GitLab groups.
- Deploys ArgoCD Image Updater through Helm, here rather than through GitOps because it creates CRDs and ClusterRoles ([docs/image-updater.md](docs/image-updater.md)).
- Creates the Traefik `IngressRoute` of the ArgoCD UI.

`config-playbook.yaml`:
- Registers the workload clusters (`qual`, `prod`) in ArgoCD, each one if its file is present and filled in.
- Creates the Secrets of Dex, Image Updater (registry read, GitOps write), GitLab Runner, SonarQube, Flagsmith, and of the monitoring stack (S3 access per component, Grafana admin and OAuth, telemetry entry point).
- Configures the OpenBao Kubernetes auth and the `openbao-snapshot` role. Asks for the root token at a hidden prompt (Enter alone skips it), reads the current state first, and only writes what is missing or different.

Secrets are read once, at the start. Missing file or unfilled value: the task shows up as `skipping`, never as an error (`ansible.cfg` displays skipped tasks for that reason). Every task handling a value runs under `no_log`, and a `rescue` prints the failing task and its message without any value.

Not done here (deployed by ArgoCD, see [gitops-hub](../gitops-hub)): OpenBao, SonarQube, Flagsmith, GitLab Runner and the monitoring stack themselves.
