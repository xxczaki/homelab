# Alerts on the programs Tetragon records (apps/tetragon). notification_policy.tf
# also sends them to Discord, because Wicek is one of the things being watched.

locals {
  # Alloy adds the stream labels. The rest comes from the event itself.
  tetragon_programs = <<-EOT
    {namespace="tetragon", container="export-stdout"} |= "process_exec" | json
      pod_namespace="process_exec.process.pod.namespace",
      pod_name="process_exec.process.pod.name",
      pod_container="process_exec.process.pod.container.name",
      binary="process_exec.process.binary",
      parent="process_exec.parent.binary",
      from_image="process_exec.process.in_init_tree",
      process_flags="process_exec.process.flags",
      arguments="process_exec.process.arguments"
  EOT

  # Nix paths are long, so the summaries only show the program's name. Other paths
  # stay whole, because a program in /tmp should stand out.
  tetragon_parent = "{{ with $labels.parent }}`{{ reReplaceAll \"^/nix/store/.*/\" \"\" . }}`{{ else }}an unknown program{{ end }}"
  tetragon_pod    = "{{ with $labels.pod_name }}`{{ $labels.pod_namespace }}/{{ . }}`{{ else }}the node itself{{ end }}"

  tetragon_alerts = {
    # Skips the container's own start scripts and cron jobs, the shell Xvfb uses to
    # set up Wicek's browser, and the Wicek agent, which runs shells all the time.
    # A shell started by the app or through kubectl exec counts. The procFS flag marks
    # programs that were already running when Tetragon started. Pi-hole's cron is part
    # of busybox, and its jobs also start shells through env, logrotate, and the pihole script.
    # When Pi-hole starts, it drops its privileges with setpriv and capsh, which start shells too.
    # Longhorn cleans up its CSI socket through a shell whenever that container stops.
    # When its driver deployer starts, two short-lived pods look for the kubelet's folder.
    # Both look the same as kubectl exec, so only those exact scripts are skipped.
    ShellInPod = {
      uid      = "tetragon-shell-in-pod"
      severity = "warning"
      expr     = <<-EOT
        sum by (pod_namespace, pod_name, binary, parent) (count_over_time(
          ${local.tetragon_programs}
          | pod_namespace != "" and pod_container != "wicek" and process_flags !~ ".*procFS.*"
          | binary =~ ".*/(sh|ash|bash|dash|zsh|fish|ksh)"
          | from_image != "true" or parent !~ ".*/(containerd-shim-runc-v2|crond?|Xvfb|sh|ash|bash|dash|[^/]+\\.sh)"
          | from_image != "true" or pod_namespace != "pi-hole" or parent !~ "/bin/busybox|/bin/setpriv|/usr/bin/env|/usr/local/bin/pihole|/usr/sbin/(capsh|logrotate)"
          | pod_namespace != "longhorn" or pod_container != "longhorn-csi-plugin" or arguments != `-c "rm -f /csi//*"`
          | pod_namespace != "longhorn" or pod_name !~ "discover-proc-(k3s|kubelet)-cmdline" or arguments !~ `(?s)-c "\s*find_(k3s|kubelet)_cmdline\(\) \{.*\}\s*find_(k3s|kubelet)_cmdline\s*"`
        [5m]))
      EOT
      summary  = "`{{ $labels.binary }}` was started by ${local.tetragon_parent} in ${local.tetragon_pod}"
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
      summary  = "`{{ $labels.binary }}` was started by ${local.tetragon_parent} in ${local.tetragon_pod}"
    }
    # A program started from an open file instead of a path. Malware does this to run
    # from memory without touching the disk. systemd and runc do it all the time.
    # After a NixOS switch, the user's systemd runs from /run/current-system.
    ProgramFromMemory = {
      uid      = "tetragon-program-from-memory"
      severity = "warning"
      expr     = <<-EOT
        sum by (pod_namespace, pod_name, binary, parent) (count_over_time(
          ${local.tetragon_programs}
          | binary =~ "/proc/(self|[0-9]+)/fd/.*|/dev/fd/.*|/?memfd:.*"
          | parent != "" and parent != "<kernel>"
          | parent !~ "(/nix/store/[^/]+|/run/current-system/systemd)/lib/systemd/systemd|/nix/store/[^/]+/bin/(runc|\\.runc-wrapped)"
        [5m]))
      EOT
      summary  = "${local.tetragon_parent} ran a program from memory in ${local.tetragon_pod}"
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
      summary  = "`{{ $labels.binary }}` was started by ${local.tetragon_parent}, which runs the Kata VMs"
    }
    KernelModuleLoaded = {
      uid      = "tetragon-kernel-module-loaded"
      severity = "warning"
      expr     = <<-EOT
        sum by (module, binary) (count_over_time(
          {namespace="tetragon", container="export-stdout"} |= "do_init_module" | json
            function="process_kprobe.function_name",
            module="process_kprobe.args[0].module_arg.name",
            binary="process_kprobe.process.binary"
          | function = "do_init_module"
        [5m]))
      EOT
      summary  = "`{{ $labels.binary }}` loaded the kernel module `{{ $labels.module }}`"
    }
    # Someone with root would probably stop Tetragon first.
    TetragonSilent = {
      uid      = "tetragon-silent"
      severity = "warning"
      expr     = "absent_over_time({namespace=\"tetragon\", container=\"export-stdout\"}[15m])"
      summary  = "Grafana has received nothing from Tetragon for 15 minutes"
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
