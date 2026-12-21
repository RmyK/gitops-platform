# Why `global.networkPolicy.create: false`

By default, the ArgoCD chart creates one `NetworkPolicy` per component (`argocd-server`, `repo-server`, `redis`...), but they are **placeholders with no real effect**: they allow all ingress traffic as long as `defaultDenyIngress` stays `false` (its default). The chart offers no key to customise their content, only an all-or-nothing switch.

Kubernetes `NetworkPolicies` are **additive**: these permissive policies kept our own restrictive rules (set through GitOps, see [gitops-hub/docs/network-policies.md](../../gitops-hub/docs/network-policies.md)) from having any effect. Traffic stayed open despite our rules, with no error and no warning. It was only found by testing a connection from a namespace that should have been refused, and was not.

So the chart's policies are disabled and fully replaced by ours, scoped precisely to `argocd-server` (not the whole namespace, so the internal traffic between ArgoCD components keeps working).

## General lesson

"Placeholder" Helm values, with no real effect until some other condition is enabled, are not specific to ArgoCD. Always check a NetworkPolicy's actual effect with an empirical test (a connection from an allowed source and from a forbidden one), never rely on the object's mere presence.
