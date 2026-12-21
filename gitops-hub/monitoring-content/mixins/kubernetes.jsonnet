// kubernetes-mixin, with our job names (those of alloy-metrics) and the cluster label set by Alloy.
// Produces nothing on its own: run by generate.sh, which selects and writes the files.
local mixin = (import 'kubernetes-mixin/mixin.libsonnet') + {
  _config+:: {
    cadvisorSelector: 'job="cadvisor"',
    kubeletSelector: 'job="kubelet"',
    kubeStateMetricsSelector: 'job="kube-state-metrics"',
    nodeExporterSelector: 'job="node-exporter"',
    // One tenant (hence one datasource) per cluster: no multi-cluster view within a dashboard.
    showMultiCluster: false,
    clusterLabel: 'cluster',
    grafanaK8s+:: {
      dashboardTags: ['kubernetes'],
      grafanaTimezone: 'browser',
    },
  },
};

{
  dashboards: mixin.grafanaDashboards,
  rules: mixin.prometheusRules,
}
