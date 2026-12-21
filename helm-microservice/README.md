# helm-microservice

Generic Helm chart for the application's microservices. One chart, reused by every service through its own set of values: no per-service chart, no per-service version.

## Contents

- Deployment
- Service
- ServiceAccount (optional, disabled by default)
- Ingress (optional, disabled by default)

## Main values

| Key | Description |
|---|---|
| `image.repository` / `image.tag` | Container image |
| `service.port` / `service.targetPort` | Exposed port / container port |
| `env` | Environment variables (list, full Kubernetes syntax) |
| `envVars` | Environment variables (map, plain values) |
| `envFromSecret` | Name of a Kubernetes Secret mounted through `envFrom` |
| `serviceAccount.create` / `serviceAccount.name` | Dedicated ServiceAccount |
| `ingress.enabled` / `ingress.host` / `ingress.className` | Exposure through an Ingress |
| `resources` | CPU/memory requests and limits |
| `livenessProbe` / `readinessProbe` | Kubernetes probes |

See `values.yaml` for the full list and the defaults.

## Testing locally

Lint:
```
helm lint .
```

Render the templates with test values:
```
helm template test-release . \
  --set image.repository=registry.example.com/platform/<service> \
  --set image.tag=<tag>
```

## Usage

This chart is never deployed on its own. Each microservice and environment references it from the GitOps repository ([gitops-apps](../gitops-apps)), through an ArgoCD ApplicationSet.
