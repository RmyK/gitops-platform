# NetworkPolicies

NetworkPolicies live in `manifests/network-policies/`, one file per namespace, as raw manifests. They are applied by the `hub-manifests` Application (`apps/hub-manifests.yaml`), which covers all of `manifests/` with `recurse: true`: no file to add in `apps/` for a new one.

The cluster runs Cilium as its CNI.

## Why the ArgoCD chart's NetworkPolicies are disabled

The ArgoCD chart creates one NetworkPolicy per component by default, but they are **placeholders with no real effect** (`from: any`, as long as `defaultDenyIngress` stays `false`). NetworkPolicies being additive, they prevented our restrictive rules from having any effect. The switch (`global.networkPolicy.create: false`) lives in bootstrap-hub (ArgoCD values), see [its doc](../../bootstrap-hub/docs/networkpolicy-argocd.md).

## ArgoCD: `argocd-server` precisely, not the whole namespace

`default-deny-ingress-argocd-server` and `allow-argocd-server-clients` only target the `argocd-server` pods, never a `podSelector: {}` that would isolate the whole `argocd` namespace. The other components (`repo-server`, `redis`, `dex`, `controller`...) are deliberately not isolated, so their internal traffic keeps working.

Allowed sources: `gitlab-runners` (sync triggered through the ArgoCD API) and `traefik` (human UI access through the `IngressRoute`).

### Pitfall: the port targets the pod, not the Service

A NetworkPolicy rule's `ports` filter traffic at the **pod** level (the container's actual `targetPort`), not the port exposed by the Service. The `argocd-server` Service maps `80/443 → 8080`: the rule therefore allows `8080`, not `80`. A rule on the wrong port gives no explicit error, just a silent timeout.

```bash
kubectl get svc argocd-server -n argocd -o jsonpath='{.spec.ports}'
```

## OpenBao: `podSelector: {}`, unlike `argocd-server`

The `openbao` namespace only holds one kind of component (the pods of the OpenBao StatefulSet): `podSelector: {}` cannot break any internal traffic.

- Port `8200`, from `gitlab-runners` (JWT auth for the CI/CD secrets), `argocd` and `traefik` (UI).
- Port `8089`, from `traefik` only, in a separate `ingress` block (mixed with `8200`, it would open it to `gitlab-runners`/`argocd` too, for no reason): the cert-manager ACME solver. See [certificates.md](certificates.md).
- Port `8200` from the OpenBao pods themselves (`podSelector: {}` without `namespaceSelector`, i.e. same namespace): the snapshot CronJob (`manifests/backups/`) runs in `openbao`.
- Port `8201` from the OpenBao pods themselves: Raft cluster traffic between the 3 nodes (request forwarding from a standby to the active leader). Without it, a non-leader cannot forward any request; symptom: `Error 500: local node not active but active cluster node not found` on any `bao` command run from a pod that is not the leader.

## SonarQube: two pods to isolate from each other, not only from the outside

The `sonarqube` namespace hosts two different things: SonarQube itself and its dedicated Postgres (see [sonarqube.md](sonarqube.md)). Hence 4 objects:

- `default-deny-ingress` (`podSelector: {}`): closes the whole namespace by default;
- `allow-sonarqube-clients` (`app: sonarqube`): port `9000` from `traefik` (UI) and `gitlab-runners` (analysis reports from the pipelines);
- `allow-sonarqube-acme-solver` (`acme.cert-manager.io/http01-solver: "true"`): port `8089` from `traefik` only;
- `allow-sonarqube-postgresql` (`app: sonarqube-postgresql`): port `5432`, only from the `app: sonarqube` pods and the backup job (`app: sonarqube-pgdump`), through `podSelector`s without `namespaceSelector`.

That last point is the main gain: the database is reachable **neither** from outside the namespace **nor** from another pod of the namespace. A namespace-wide `podSelector: {}` (the choice made for OpenBao) would have left Postgres open to any neighbour.

> **Pitfall fixed: the `8089` rule targeted the wrong pod.** It used to be a block of `allow-sonarqube-clients`, hence attached to `podSelector app: sonarqube`. But the ACME solver is a separate pod, created by cert-manager for the HTTP-01 challenge, which does not carry that label but `acme.cert-manager.io/http01-solver: "true"`. The rule opened `8089` on the SonarQube pod (which does not listen on it), while the solver stayed closed by `default-deny-ingress`: certificate renewal would have failed silently (`Certificate` `Ready: False`, old certificate kept until expiry). Hence a dedicated rule, targeted on the solver's own label.

## Flagsmith: three components, and the ACME solver targeted by its own label

Same logic as SonarQube, with one more component: the API and the UI are two separate Deployments, plus the dedicated Postgres. See [flagsmith.md](flagsmith.md).

- `default-deny-ingress` (`podSelector: {}`);
- `allow-flagsmith-api` (`app.kubernetes.io/component: api`): port `8000` from `traefik` (UI in the browser and the applications' SDKs, all coming through the `IngressRoute`) and from the frontend pods;
- `allow-flagsmith-frontend` (`app.kubernetes.io/component: frontend`): port `8080` from `traefik` only;
- `allow-flagsmith-acme-solver`: port `8089` from `traefik`;
- `allow-flagsmith-postgresql` (`app: flagsmith-postgresql`): port `5432`, only from the API pods and the backup job (`app: flagsmith-pgdump`).

A wrong label leaves the pod closed by the `default-deny`, with no symptom but a timeout: check with `kubectl get pods -n flagsmith --show-labels`.

## Monitoring: also filtered on egress

Unlike the other hub namespaces, `monitoring` (LGTM stack, see [monitoring.md](monitoring.md)) is filtered on ingress **and egress**. Rules were added step by step: each component validated alone first, then its rules added and tested.

- `default-deny-ingress` and `allow-monitoring-internal-ingress` (`podSelector: {}`): nothing enters from outside, everything flows inside. No port filtering inside: every component talks to the others (Grafana to Mimir, Loki, Tempo; memberlist between Mimir components).
- `default-deny-egress`: nothing leaves without an explicit rule.
- `allow-monitoring-dns`: to the `k8s-app: coredns` pods of `kube-system`, port `53` UDP and TCP. On this cluster the label is `k8s-app: coredns`, **not** `k8s-app: kube-dns`: a wrong label cuts all DNS resolution in the namespace.
- `allow-monitoring-internal-egress`: counterpart of the internal ingress rule.
- `allow-mimir-s3`, `allow-loki-s3`, `allow-tempo-s3`: to the S3 endpoint's address, port `443`, each limited to its own tool's pods. Loki's also requires `app.kubernetes.io/component: single-binary`: the nginx gateway carries `name: loki` too, but has no business with S3.
- `allow-bucket-usage-s3`: same destination, for the bucket-usage CronJob.
- `allow-grafana-clients`: port `3000` (the pod's, the Service exposes `80`) from `traefik`.
- `allow-telemetry-gateways` (Mimir and Loki gateways): port `8080` from `traefik`, for the telemetry entry point of the workload clusters (see [monitoring.md](monitoring.md#telemetry-entry-point)).
- `allow-telemetry-tempo`: port `4318` (OTLP HTTP) only from `traefik`. The read API (`3200`) stays closed from outside.
- `allow-monitoring-acme-solver`: port `8089` from `traefik` (same pitfall as SonarQube).
- `allow-grafana-gitlab`: to GitLab's address, port `443`. SSO sends the browser through GitLab, but the code-for-token exchange and the profile/groups lookup happen **from the Grafana pod**: without this rule, the GitLab login fails when coming back to Grafana.

> **Pitfall: a rule on a public IP does not follow DNS.** If the S3 endpoint or GitLab changes address, the flow ends in a plain timeout. First reflex on an S3 or SSO error: `nslookup <host>` and compare with the rule's `cidr`.

- `allow-alloy-kube-api` (`app.kubernetes.io/name: alloy`): port `6443`, no destination, to the Kubernetes API.
- `allow-alloy-metrics-nodes`: ports `10250` (kubelets) and `9100` (node-exporter), no destination.
- `allow-alloy-metrics-kube-state-metrics`: port `8080` to `infra-monitoring`.

> **Reaching the Kubernetes API or the nodes under Cilium: by port, never by address.** With Cilium (`policy-cidr-match-mode` unset), an `ipBlock` rule does **not** apply to node addresses, the API server's included: it is accepted without error and opens nothing. A rule with only `ports`, without `to`, covers every destination, nodes included. Use the actual port (`6443` for the API, not the Service's `443`).

Checks specific to this namespace:

```bash
# Positive S3: single-replica components, state read back from S3, restart without loss
kubectl rollout restart statefulset/mimir-store-gateway statefulset/mimir-compactor -n monitoring
kubectl logs -n monitoring mimir-store-gateway-0 | grep -E 'Object storage config successfully checked|synchronized TSDB blocks'

# Positive internal: the 3 ingesters ACTIVE in the ring, no memberlist error
kubectl port-forward -n monitoring svc/mimir-distributor 8080:8080   # then http://localhost:8080/ingester/ring
kubectl logs -n monitoring -l app.kubernetes.io/name=mimir --since=10m | grep -iE 'memberlist.*(error|fail)'

# Negative ingress: from default, must time out
kubectl run netpol-test --rm -it --image=curlimages/curl --restart=Never -n default -- curl -sS --max-time 5 http://mimir-gateway.monitoring.svc.cluster.local

# Negative egress: pod without an Alloy label in monitoring, API and kubelet must time out
kubectl run netpol-test --rm -it --image=curlimages/curl --restart=Never -n monitoring -- sh -c "curl -skS --max-time 5 https://kubernetes.default.svc/version; curl -skS --max-time 5 https://<node-ip>:10250/metrics"

# Negative egress: pod without a Mimir, Loki or Tempo label, DNS OK but S3 must time out
kubectl run netpol-test --rm -it --image=curlimages/curl --restart=Never -n monitoring -- sh -c "nslookup s3.example.com; curl -sS --max-time 5 https://s3.example.com"
```

## Validation: never trust the object alone

A NetworkPolicy can exist, look correct, and have no effect at all (it happened twice on this cluster). Always validate empirically, from an allowed source and from a forbidden one:

```bash
# Negative: from a namespace that is not allowed, must time out
kubectl run netpol-test --rm -it --image=curlimages/curl --restart=Never -n default -- curl -sS --max-time 5 http://argocd-server.argocd.svc.cluster.local:8080

# Positive: from gitlab-runners, must answer
kubectl run netpol-test --rm -it --image=curlimages/curl --restart=Never -n gitlab-runners -- curl -sS --max-time 5 http://argocd-server.argocd.svc.cluster.local:8080
```
