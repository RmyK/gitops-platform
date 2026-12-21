# Changelog

SemVer, one Git tag `X.Y.Z` per version (no `v` prefix).

## 1.0.0

- Role `argocd_rbac`, extracted from `bootstrap-cluster`. Adds `no_log` on the creation of the long-lived token.
- Role `registry_pull_secrets`, extracted from `bootstrap-cluster`. Adds a check of the namespaces and of leftover `CHANGEME` values before any write to the cluster.
