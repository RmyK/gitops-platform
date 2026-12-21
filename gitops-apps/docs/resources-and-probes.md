# Sizing resources and probes

The [generic chart](../../helm-microservice) accepts `resources`, `livenessProbe` and `readinessProbe`, all empty by default. Why they matter:

- **Without requests**, Kubernetes schedules pods blindly: one node can be overloaded while another sits idle, and nothing tells whether the cluster can absorb more load.
- **Without a memory limit**, a memory leak in one application can starve the whole node.
- **Without probes**, a stuck application keeps receiving traffic and is never restarted.

## 1. Measure

**With Grafana**: folder **Applications**, dashboard **Workload** or **Pod**, over **at least 7 days** (to include batch jobs and peaks).

| To record per application | Panel |
|---|---|
| Usual CPU and peak CPU | CPU Usage (Workload or Pod) |
| Maximum memory | Memory Usage (Workload), Memory Usage (WSS) (Pod) |
| CPU throttling | CPU Throttling (Pod), once limits are set |

Without metrics yet, a point-in-time measurement is possible (repeat it at different times, peaks included):

```bash
kubectl --context qual top pod -n dev-shop
```

## 2. Set the values

| Resource | Rule | Why |
|---|---|---|
| **Memory: request = limit** | maximum observed memory **+ 25 to 30 %** | The pod is guaranteed its memory and is never the first one evicted; above it, it is killed (`OOMKilled`) instead of hurting its neighbours |
| **CPU: request** | usual CPU (7-day median) | Used for scheduling and for sharing CPU between pods |
| **CPU: limit** | **at least `1` (1 core)**, and 2 to 4 times the request | .NET derives its processor count (`Environment.ProcessorCount`, thread pool size) from the CPU limit, rounded up: below 1 core, the application behaves as on a single-processor machine |

.NET specifics:

- The garbage collector caps its heap at **75 % of the container memory limit** by default. The remaining 25 % is for the rest of the process. Memory plateauing near the limit means a heap under pressure: raise the limit.
- For a small, lightly used service with a large footprint: try `DOTNET_gcServer: "0"` (workstation GC, leaner), and measure before and after.

Starting point when no measurement is available, **to adjust as soon as the first measurements come in**:

```yaml
resources:
  requests:
    cpu: 100m
    memory: 512Mi
  limits:
    cpu: "1"
    memory: 512Mi
```

## 3. Add the probes

**Test each application's endpoint before adding its probes**: a probe on a missing path (404) or on an authenticated one (401) makes the pod restart in a loop.

```bash
kubectl --context qual -n dev-shop run curl --rm -it --image=curlimages/curl -- \
  curl -s -o /dev/null -w '%{http_code}\n' http://sample-api:8080/health/live
```

```yaml
readinessProbe:          # "ready to receive traffic?"; on failure: removed from the Service, not restarted
  httpGet:
    path: /health/ready
    port: 8080
  periodSeconds: 10
  failureThreshold: 3
livenessProbe:           # "still alive?"; on failure: restarted
  httpGet:
    path: /health/live
    port: 8080
  initialDelaySeconds: 30
  periodSeconds: 20
  failureThreshold: 3
```

The liveness probe **must not depend** on the database or another service: if the database goes down, every application would restart in a loop. Those dependencies belong in the readiness probe. Hence two paths: `/health/live` without dependencies, `/health/ready` with them.

## 4. Where to write the values

In the application's `values-<env>.yaml` (same level as `envVars`), then commit on `main`: ArgoCD redeploys.

Recommended order:

1. **dev**: set the values, observe for a week;
2. **rec**: `values-rec-blue.yaml` **and** `values-rec-green.yaml` (both colours must stay identical);
3. **prod**: `values-prod-blue.yaml` and `values-prod-green.yaml`.

## 5. Check after deployment

```bash
# Restarts and last cause (OOMKilled = memory limit too low)
kubectl --context qual get pods -n dev-shop
kubectl --context qual get pod <pod> -n dev-shop -o jsonpath='{.status.containerStatuses[0].lastState}'

# Pod stuck in Pending = no node has room left for its requests
kubectl --context qual describe pod <pod> -n dev-shop | grep -A5 Events
```

In Grafana: high **CPU Throttling** means a CPU limit too low. Dashboard **Platform > Cluster**, panels **CPU Requests Commitment** and **Memory Requests Commitment**: share of the cluster reserved by requests (above 80 %, there is no headroom left for a load increase).
