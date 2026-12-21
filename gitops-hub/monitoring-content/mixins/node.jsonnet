// node-mixin (node_exporter repository), with the job name of the cluster's node-exporter as collected by alloy-metrics.
// Produces nothing on its own: run by generate.sh, which selects and writes the files.
local mixin = (import 'node-mixin/mixin.libsonnet') + {
  _config+:: {
    nodeExporterSelector: 'job="node-exporter"',
    showMultiCluster: false,
    clusterLabel: 'cluster',
    dashboardTags: ['nodes'],
  },
};

{
  dashboards: mixin.grafanaDashboards,
  rules: mixin.prometheusRules,
}
