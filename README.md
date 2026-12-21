# DevOps platform: GitOps, Kubernetes, Ansible

The code of a DevOps platform I designed and built for a microservices application (.NET): a hub cluster running the team's tooling, workload clusters running the application, and the CI/CD chain from commit to production. Everything is declarative: Ansible bootstraps what must exist before GitOps, ArgoCD deploys the rest from Git.

This is a sanitised copy of a real platform: company names, hosts and credentials are replaced with neutral placeholders (`example.com`, `platform`, `shop`, documentation IP ranges). The structure, the choices and the pitfalls documented along the way are the real ones.

## Architecture

```
                        ┌──────────────────────────── DevOps hub cluster ─────────────────────────────┐
  bootstrap-hub ──────▶ │ ArgoCD + Image Updater (Ansible: CRDs, cluster-scoped RBAC, secrets)        │
  (Ansible)             │                                                                             │
                        │ root-app ──▶ gitops-hub ──▶ OpenBao · SonarQube · Flagsmith · GitLab Runner │
                        │                          └▶ Mimir · Loki · Tempo · Grafana · Alloy (LGTM)   │
                        │                                                                             │
                        │ shop-root ─▶ gitops-apps ──┐ (helm-microservice chart + values per env)     │
                        └────────────────────────────┼────────────────────────────────────────────────┘
                                                     │ ArgoCD, namespace-scoped rights only
                                  ┌──────────────────┴──────────────────┐
  bootstrap-cluster ─▶ ┌────────── qual ──────────┐          ┌────────── prod ──────────┐
  (Ansible +           │ dev · rec-blue · rec-green│          │ prod-blue · prod-green   │
   ansible-cluster)    │ monitoring agents (Alloy) │          │ monitoring agents (Alloy)│
                       └───────────────────────────┘          └──────────────────────────┘
                                   └────────── telemetry (HTTPS, one tenant per cluster) ──▶ hub
```

## Repositories

| Folder | What it is | Highlights |
|---|---|---|
| [bootstrap-hub](bootstrap-hub) | Ansible: bootstrap of the hub cluster | ArgoCD with least-privilege RBAC (read cluster-wide, write per namespace), GitLab SSO, idempotent OpenBao configuration, secrets from uncommitted files with `no_log` everywhere |
| [gitops-hub](gitops-hub) | GitOps repository of the hub (ArgoCD) | App of apps, ApplicationSets, multi-tenant LGTM stack on S3 without persistent volumes, NetworkPolicies on ingress and egress, backups with tested restores, alerts and dashboards as code |
| [bootstrap-cluster](bootstrap-cluster) | Ansible: bootstrap of the workload clusters (qual, prod) | One playbook, one inventory per cluster, namespace-scoped rights only, guard rails before any write |
| [ansible-cluster](ansible-cluster) | Ansible collection `platform.cluster` | Reusable roles with `argument_specs` validation, versioned and released by CI |
| [gitops-apps](gitops-apps) | GitOps repository of the application | Matrix ApplicationSet (service x environment), blue/green, locked-down AppProject, template microservice |
| [helm-microservice](helm-microservice) | Generic Helm chart | One chart for every microservice |
| [ci-components](ci-components) | GitLab CI/CD components | Secrets from OpenBao through short-lived JWTs, promotion with semantic versioning and image retag, OpenAPI contract publishing |

## From commit to production

```
 commit on main
   ├─ pipeline (GitLab Runner on the hub, rootless Buildah)
   │    ├─ fetch-secrets: GitLab JWT → OpenBao → SONAR_TOKEN...
   │    ├─ build, tests, SonarQube analysis
   │    └─ image registry.example.com/platform/<service>:<sha8>
   │
   ├─ dev (automatic)
   │    ArgoCD Image Updater sees the new tag → commits it to gitops-apps → ArgoCD deploys to dev-shop
   │
   └─ rec / prod (manual button per environment)
        promote job: version from conventional commits (git-cliff), image retagged (skopeo),
        commit to gitops-apps, Git tag on the project → ArgoCD deploys to rec-shop-<colour> / prod-shop-<colour>
```

## Design principles

- **Git is the source of truth.** A merge on `main` is a deployment; rollback is a commit. Even automatic dev updates are written back to Git rather than applied live.
- **Least privilege, enforced by structure.** ArgoCD cannot touch cluster-scoped resources on the hub beyond one named exception; on the workload clusters it only has namespace-scoped rights. Anything that needs more (CRDs, ClusterRoles) goes through Ansible, reviewed and run by a human.
- **No secret in Git, no long-lived secret where avoidable.** CI jobs authenticate to OpenBao with GitLab-signed JWTs; the backup job with its Kubernetes ServiceAccount. The remaining secrets live in uncommitted files with committed `.example` templates.
- **Trust nothing that has not been tested.** NetworkPolicies are validated by real connections, backups by actual restores, S3 storage by end-to-end write-and-read tests. The docs record each pitfall met along the way, and how it was found.
- **Silent failures get an alert.** CronJobs, exporters owned by other teams, the alerting chain itself (watchdog), bucket quotas: whatever ArgoCD does not show is covered by an alert.

## Stack

Kubernetes, ArgoCD (ApplicationSets, Image Updater, Dex), Helm, Kustomize, Ansible, GitLab CI/CD (components, to-be-continuous), OpenBao, Traefik, cert-manager, Cilium NetworkPolicies, Grafana LGTM (Mimir, Loki, Tempo, Grafana, Alloy, OpenTelemetry), SonarQube, Flagsmith, PostgreSQL, Buildah, S3.
