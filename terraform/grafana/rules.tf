# Grafana-managed alert rules.
#
# These were previously PrometheusRule CRDs synced into the Mimir ruler by
# Alloy (apps/alerting-rules). Mimir-managed alerts route to the cloud
# Alertmanager, which has no notification config, so they never reached
# OnCall. Defining them as Grafana-managed rules routes them through the
# Grafana Alertmanager -> notification policy -> Grafana OnCall / Discord.

locals {
  # Cloud Prometheus (Mimir) data source the rules query against.
  prom_ds_uid = "grafanacloud-prom"
  # Cloud Logs (Loki) data source, used by the rules in tetragon.tf.
  loki_ds_uid = "grafanacloud-logs"
}

resource "grafana_folder" "cluster_alerts" {
  title = "Cluster Alerts"
}

locals {
  alert_rules = {
    PodCrashLoopBackOff = {
      uid        = "pod-crash-loop-back-off"
      expr       = "kube_pod_container_status_waiting_reason{reason=\"CrashLoopBackOff\"}"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "5m0s"
      comparison = "gt"
      threshold  = 0
      severity   = "critical"
      summary    = "Pod {{ $labels.namespace }}/{{ $labels.pod }} is in CrashLoopBackOff"
      no_data    = "Ok"
      on_error   = "Error"
    }
    PodHighRestartRate = {
      uid        = "pod-high-restart-rate"
      expr       = "count by (namespace) (increase(kube_pod_container_status_restarts_total[1h]) > 5)"
      lookback   = "1h0m0s"
      interval   = "1m"
      pending    = "10m0s"
      comparison = "gt"
      threshold  = 0
      severity   = "warning"
      summary    = "{{ humanize $values.B.Value }} pod(s) in namespace {{ $labels.namespace }} restarted more than 5 times in the last hour"
      no_data    = "Ok"
      on_error   = "Error"
    }
    PodNotReady = {
      uid        = "pod-not-ready"
      expr       = "kube_pod_status_ready{condition=\"true\"} unless on(namespace, pod) (kube_pod_status_phase{phase=\"Succeeded\"} == 1)"
      lookback   = "15m0s"
      interval   = "1m"
      pending    = "15m0s"
      comparison = "lt"
      threshold  = 1
      severity   = "warning"
      summary    = "Pod {{ $labels.namespace }}/{{ $labels.pod }} has not been ready for 15m"
      no_data    = "Ok"
      on_error   = "Error"
    }
    PodPending = {
      uid        = "pod-pending"
      expr       = "kube_pod_status_phase{phase=\"Pending\"}"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "15m0s"
      comparison = "gt"
      threshold  = 0
      severity   = "warning"
      summary    = "Pod {{ $labels.namespace }}/{{ $labels.pod }} stuck in Pending"
      no_data    = "Ok"
      on_error   = "Error"
    }
    NodeNotReady = {
      uid        = "node-not-ready"
      expr       = "kube_node_status_condition{condition=\"Ready\",status=\"true\"}"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "5m0s"
      comparison = "lt"
      threshold  = 1
      severity   = "critical"
      summary    = "Node {{ $labels.node }} is not ready"
      no_data    = "Ok"
      on_error   = "Error"
    }
    # A single etcd server can't finish deleting its own node, so the mark stays
    # until someone removes it: docs/clear-node-deletion.md
    NodeMarkedForDeletion = {
      uid        = "node-marked-for-deletion"
      expr       = "kube_node_deletion_timestamp"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "15m0s"
      comparison = "gt"
      threshold  = 0
      severity   = "warning"
      summary    = "Node {{ $labels.node }} is marked for deletion. Don't clear its finalizer or add a server, see docs/clear-node-deletion.md"
      no_data    = "Ok"
      on_error   = "Error"
    }
    NodeHighCpuUsage = {
      uid        = "node-high-cpu-usage"
      expr       = "(1 - avg by (instance) (rate(node_cpu_seconds_total{mode=\"idle\"}[5m]))) * 100"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "15m0s"
      comparison = "gt"
      threshold  = 85
      severity   = "warning"
      summary    = "CPU usage above 85% on {{ $labels.instance }} ({{ humanize $values.B.Value }}%)"
      no_data    = "Ok"
      on_error   = "Error"
    }
    NodeHighMemoryUsage = {
      uid        = "node-high-memory-usage"
      expr       = "(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "10m0s"
      comparison = "gt"
      threshold  = 90
      severity   = "warning"
      summary    = "Memory usage above 90% on {{ $labels.instance }} ({{ humanize $values.B.Value }}%)"
      no_data    = "Ok"
      on_error   = "Error"
    }
    PVCUsageHigh = {
      uid        = "pvc-usage-high"
      expr       = "(kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes) * 100"
      lookback   = "10m0s"
      interval   = "2m"
      pending    = "15m0s"
      comparison = "gt"
      threshold  = 85
      severity   = "warning"
      summary    = "PVC {{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} is {{ humanize $values.B.Value }}% full"
      no_data    = "Ok"
      on_error   = "Error"
    }
    ArgoAppNotSynced = {
      uid        = "argo-app-not-synced"
      expr       = "max by (namespace, name) (argocd_app_info{sync_status!=\"Synced\"} or argocd_app_info{phase=~\"Failed|Error\"})"
      lookback   = "10m0s"
      interval   = "1m"
      pending    = "30m0s"
      comparison = "gt"
      threshold  = 0
      severity   = "warning"
      summary    = "Argo CD app {{ $labels.name }} has been out of sync or failing to sync for 30m"
      no_data    = "Ok"
      on_error   = "Error"
    }
    # The watchdog must fire when the metrics pipeline goes silent.
    MetricsPipelineDown = {
      uid        = "metrics-pipeline-down"
      expr       = "count(up)"
      lookback   = "5m0s"
      interval   = "1m"
      pending    = "2m0s"
      comparison = "lt"
      threshold  = 1
      severity   = "warning"
      summary    = "No metrics are reaching Grafana Cloud – cluster observability is down"
      no_data    = "Alerting"
      on_error   = "Alerting"
    }
  }
}

# Keep the raw value in B for annotations. Only C determines whether to fire.
resource "grafana_apps_rules_alertrule_v1beta1" "cluster" {
  for_each = local.alert_rules

  metadata {
    uid        = each.value.uid
    folder_uid = grafana_folder.cluster_alerts.uid
  }

  spec {
    title = each.key
    trigger {
      interval = each.value.interval
    }
    for            = each.value.pending
    labels         = { severity = each.value.severity }
    annotations    = { summary = each.value.summary }
    no_data_state  = each.value.no_data
    exec_err_state = each.value.on_error
    expressions = {
      A = {
        datasource_uid      = local.prom_ds_uid
        relative_time_range = { from = each.value.lookback, to = "0s" }
        model = jsonencode({
          refId         = "A"
          datasource    = { type = "prometheus", uid = local.prom_ds_uid }
          expr          = each.value.expr
          instant       = true
          range         = false
          intervalMs    = 1000
          maxDataPoints = 43200
        })
      }
      B = {
        model = jsonencode({
          refId         = "B"
          type          = "reduce"
          expression    = "A"
          reducer       = "last"
          datasource    = { type = "__expr__", uid = "__expr__" }
          intervalMs    = 1000
          maxDataPoints = 43200
        })
      }
      C = {
        source = true
        model = jsonencode({
          refId         = "C"
          type          = "threshold"
          expression    = "B"
          conditions    = [{ evaluator = { type = each.value.comparison, params = [each.value.threshold] } }]
          datasource    = { type = "__expr__", uid = "__expr__" }
          intervalMs    = 1000
          maxDataPoints = 43200
        })
      }
    }
  }
}
