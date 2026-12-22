# Alerts on the programs Tetragon records (apps/tetragon). notification_policy.tf
# also sends them to Discord, because Wicek is one of the things being watched.

locals {
  # Alloy adds the stream labels. The rest comes from the event itself.
  tetragon_programs = <<-EOT
    {namespace="tetragon", container="export-stdout"} |= "process_exec" | json
      pod_namespace="process_exec.process.pod.namespace",
      pod_name="process_exec.process.pod.name",
      binary="process_exec.process.binary",
      parent="process_exec.parent.binary",
      from_image="process_exec.process.in_init_tree"
  EOT

  tetragon_alerts = {
    # Skips the container's own start scripts and cron jobs, and Wicek, which runs
    # shells all the time. A shell started by the app or through kubectl exec counts.
    ShellInPod = {
      uid      = "tetragon-shell-in-pod"
      severity = "warning"
      expr     = <<-EOT
        sum by (pod_namespace, pod_name, binary, parent) (count_over_time(
          ${local.tetragon_programs}
          | pod_namespace != "" and pod_namespace != "wicek"
          | binary =~ ".*/(sh|ash|bash|dash|zsh|fish|ksh)"
          | from_image != "true" or parent !~ ".*/(containerd-shim-runc-v2|crond?|sh|ash|bash|dash|[^/]+\\.sh)"
        [5m]))
      EOT
      summary  = "{{ $labels.binary }} was started by {{ $labels.parent }} in {{ $labels.pod_namespace }}/{{ $labels.pod_name }}"
    }
    ProgramFromTemporaryFolder = {
      uid      = "tetragon-program-from-temporary-folder"
      severity = "critical"
      expr     = <<-EOT
        sum by (pod_namespace, pod_name, binary, parent) (count_over_time(
          ${local.tetragon_programs}
          | binary =~ "(/var)?/tmp/.*|/dev/shm/.*"
        [5m]))
      EOT
      summary  = "{{ $labels.binary }} was started by {{ $labels.parent }} in {{ with $labels.pod_name }}{{ $labels.pod_namespace }}/{{ . }}{{ else }}the node itself{{ end }}"
    }
    # QEMU runs the Kata VMs and has no reason to start anything, so this can
    # mean that something got out of a VM.
    ProgramStartedByQemu = {
      uid      = "tetragon-program-started-by-qemu"
      severity = "critical"
      expr     = <<-EOT
        sum by (pod_namespace, pod_name, binary, parent) (count_over_time(
          ${local.tetragon_programs}
          | parent =~ ".*/qemu-system-[^/]+"
        [5m]))
      EOT
      summary  = "{{ $labels.binary }} was started by {{ $labels.parent }}, which runs the Kata VMs"
    }
    TetragonPolicyNotLoaded = {
      uid      = "tetragon-policy-not-loaded"
      severity = "critical"
      expr     = "sum(count_over_time({namespace=\"tetragon\", container=\"tetragon\"} |= \"adding tracing policy failed\" [5m]))"
      summary  = "Tetragon could not load a policy. Its logs say which one and why."
    }
  }
}

resource "grafana_apps_rules_alertrule_v1beta1" "tetragon" {
  for_each = local.tetragon_alerts

  metadata {
    uid        = each.value.uid
    folder_uid = grafana_folder.cluster_alerts.uid
  }

  spec {
    title = each.key
    trigger {
      interval = "1m"
    }
    labels         = { severity = each.value.severity, category = "security" }
    annotations    = { summary = each.value.summary }
    no_data_state  = "Ok"
    exec_err_state = "Error"
    expressions = {
      A = {
        datasource_uid      = local.loki_ds_uid
        relative_time_range = { from = "5m0s", to = "0s" }
        model = jsonencode({
          refId         = "A"
          datasource    = { type = "loki", uid = local.loki_ds_uid }
          expr          = each.value.expr
          queryType     = "instant"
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
          conditions    = [{ evaluator = { type = "gt", params = [0] } }]
          datasource    = { type = "__expr__", uid = "__expr__" }
          intervalMs    = 1000
          maxDataPoints = 43200
        })
      }
    }
  }
}
