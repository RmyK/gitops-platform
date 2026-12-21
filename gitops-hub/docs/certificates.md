# TLS certificates (cert-manager)

## Who owns what

**Cluster administrators**:
- The PKI trust chain itself (the `ClusterIssuer`, connected to their ACME server): we consume it, we do not own it.
- Each DNS record, per host, unless a wildcard `*.devops.example.com` exists (check before requesting a record for a new tool).

**Us, through GitOps, fully autonomous**:
- The whole lifecycle of the certificate: initial issuance **and** every future renewal, without ever recreating an object by hand.

## How it works

One `Certificate` object per tool, declared in `manifests/certificates/`, references the cluster's issuer by name. cert-manager watches it and regenerates the TLS `Secret` before expiry, with no intervention.

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: <tool>-secret-tls
  namespace: <namespace>
spec:
  secretName: <tool>-secret-tls
  dnsNames:
    - <tool>.devops.example.com
  issuerRef:
    name: <cluster-issuer-name>
    kind: ClusterIssuer
```

`secretName` must match **exactly** the one referenced by the tool's `IngressRoute` (`spec.tls.secretName`), otherwise Traefik keeps serving its default certificate. See [routing.md](routing.md).

## The issuer's name: check it every time

Never assume the same name from one cluster to another:

```bash
kubectl get clusterissuer
kubectl get issuer -A     # if the issuer is namespaced rather than cluster-wide
```

An `issuerRef` pointing to a missing issuer leaves the `Certificate` `False`/`Pending` forever, and the only visible symptom is a TLS warning in the browser.

## The resulting TLS Secret: never managed through GitOps

cert-manager creates and updates it as a side effect of the `Certificate`. Declaring it in Git would create an ownership conflict with cert-manager.

## RBAC: namespaced, the standard case

`Certificate` is a **namespaced** resource, unlike the `ClusterRoleBinding` pitfall met with OpenBao (a `RoleBinding` can never grant rights on a cluster-scoped resource). `hub-deployer`, already bound in the right namespaces, only needs a standard rule on `cert-manager.io/certificates` (bootstrap-hub, `templates/hub-deployer-rbac.yaml.j2`).

The ephemeral objects of the ACME challenge (`acmesolver` pod...) are created by cert-manager with its own ServiceAccount.

## NetworkPolicy: the ACME solver's port

The `acmesolver` pod (port `8089`, ephemeral, created in the tool's namespace) must be reachable by Traefik to route the HTTP-01 challenge. See [network-policies.md](network-policies.md).

## Certificates managed

Naming convention: `<tool>-secret-tls`, identical for `metadata.name`, `spec.secretName` and the `IngressRoute`'s `tls.secretName`. Three values to keep aligned.

| Tool | Host | `secretName` | `IngressRoute` declared in |
|---|---|---|---|
| ArgoCD | `argocd.devops.example.com` | `argocd-secret-tls` | Ansible (bootstrap-hub), not here |
| OpenBao | `openbao.devops.example.com` | `openbao-secret-tls` | `manifests/routing/` |
| SonarQube | `sonarqube.devops.example.com` | `sonarqube-secret-tls` | `manifests/routing/` |
| Flagsmith | `flagsmith.devops.example.com` | `flagsmith-secret-tls` | `manifests/routing/` |
| Grafana | `grafana.devops.example.com` | `grafana-secret-tls` | `manifests/routing/` (namespace `monitoring`) |
| Telemetry entry point | `telemetry.devops.example.com` | `telemetry-secret-tls` | `manifests/routing/` (namespace `monitoring`) |

```bash
kubectl get certificate -A
```
