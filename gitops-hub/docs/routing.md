# Routing (Traefik IngressRoute)

The hub tools are exposed through `IngressRoute`s (Traefik CRD), declared in `manifests/routing/`, **not** through standard `Ingress`es: Traefik's `kubernetescrd` provider is what actually routes on this cluster.

## The `ingress.class` annotation is mandatory, and its absence is silent

Traefik runs here with `--providers.kubernetescrd.ingressClass`, which makes it **simply ignore** any `IngressRoute` without the matching annotation:

```yaml
metadata:
  annotations:
    kubernetes.io/ingress.class: traefik
```

Without it: no error, no event, no log. The object exists, ArgoCD shows it `Synced`/`Healthy`, and the host answers 404 forever. A misleading symptom that sends you looking at DNS or certificates when the problem is here.

## Anatomy of a hub `IngressRoute`

```yaml
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: <tool>-server
  namespace: <tool-namespace>
  annotations:
    kubernetes.io/ingress.class: traefik
spec:
  entryPoints:
    - websecure
  routes:
    - kind: Rule
      match: "Host(`<tool>.devops.example.com`)"
      middlewares:
        - name: ip-allowlist
          namespace: routes
      services:
        - name: <actual-service-name>
          namespace: <tool-namespace>
          port: <service-port>
  tls:
    secretName: <tool>-secret-tls
```

### `middlewares`: `ip-allowlist`, owned by the cluster administrators

The middleware lives in the `routes` namespace, which we do not own. We **reference** it, we never declare or change it here. Every hub UI goes through it: none is openly exposed on the internet.

### `tls.secretName`: must match the `Certificate`, character for character

On a mismatch, Traefik reports no error: it serves **its default self-signed certificate**, and the browser shows a TLS warning while the `Certificate` is `Ready`. See [certificates.md](certificates.md).

### `services.name`: the actual Service name, often not the one you expect

Each chart has its own naming convention. Never guess, always list:

```bash
kubectl get svc -n <namespace>
```

| Tool | Service | Port | Pitfall |
|---|---|---|---|
| OpenBao | `openbao-ui` | `8200` | The chart creates several Services (`openbao`, `openbao-active`, `openbao-standby`, `openbao-internal`, `openbao-ui`): the web UI needs `openbao-ui` |
| SonarQube | `sonarqube-sonarqube` | `9000` | The chart always concatenates `<release>-<chart>`, see [sonarqube.md](sonarqube.md) |
| Flagsmith | `flagsmith-api` / `flagsmith-frontend` | `8000` / `8080` | Two Services behind one host: `/api/` and `/health` to the API, the rest to the UI, see [flagsmith.md](flagsmith.md) |
| Grafana | `grafana` | `80` | The pod listens on `3000`: `80` in the `IngressRoute`, `3000` in the `NetworkPolicy`. Namespace `monitoring` |
| ArgoCD | `argocd-server` | `80` | `IngressRoute` created by Ansible (bootstrap-hub), not here |

## The port in an `IngressRoute` is the Service's, not the pod's

Unlike a `NetworkPolicy`, which filters on the container's actual port (`targetPort`), an `IngressRoute` targets the port exposed by the Service. For ArgoCD (Service 80 → pod 8080), that gives a network rule on `8080` and an `IngressRoute` on `80` for the same flow. Do not align one on the other by reflex. See [network-policies.md](network-policies.md).

## ArgoCD itself is the exception

`argocd.devops.example.com` is routed by Ansible (bootstrap-hub, `init-playbook.yaml`), not from this repository: its UI must be reachable before ArgoCD can sync anything, including its own `IngressRoute`. Its `Certificate` is managed here though: cert-manager has no such circular dependency.

## Checking

```bash
# The host answers, with the right certificate (not Traefik's default)
curl -sSv https://<tool>.devops.example.com 2>&1 | grep -E "subject:|issuer:|HTTP/"

# Traefik sees the IngressRoute (otherwise: ingress.class annotation)
kubectl describe ingressroute <name> -n <namespace>
```

A permanent 404 points to the annotation or the `match`. A certificate warning points to `tls.secretName`. A timeout points to the `NetworkPolicy` or the `ip-allowlist`, not to the `IngressRoute`.

## Official documentation

- [Traefik - IngressRoute (Kubernetes CRD)](https://doc.traefik.io/traefik/routing/providers/kubernetes-crd/)
- [Traefik - IPAllowList middleware](https://doc.traefik.io/traefik/middlewares/http/ipallowlist/)
