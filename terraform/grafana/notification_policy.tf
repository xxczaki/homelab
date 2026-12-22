resource "grafana_apps_notifications_routingtree_v1beta1" "default" {
  metadata {
    # Grafana Cloud exposes the existing root tree under this name.
    uid = "user-defined"
  }
  spec {
    defaults {
      receiver        = grafana_apps_notifications_receiver_v1beta1.oncall.spec.title
      group_by        = ["alertname", "namespace"]
      group_wait      = "30s"
      group_interval  = "5m"
      repeat_interval = "4h"
    }
    # Only critical alerts page. OnCall needs its own route, because the default
    # receiver only gets alerts that no route matches.
    routes {
      receiver = grafana_apps_notifications_receiver_v1beta1.oncall.spec.title
      matchers = [{ label = "severity", type = "=", value = "critical" }]
      continue = true
    }
    routes {
      receiver = grafana_apps_notifications_receiver_v1beta1.wicek.spec.title
      continue = true
    }
    # Wicek can't report its own outage, so those alerts go to Discord too.
    routes {
      receiver = grafana_apps_notifications_receiver_v1beta1.discord.spec.title
      matchers = [{ label = "namespace", type = "=~", value = "discord-bot|wicek" }]
      continue = true
    }
    routes {
      receiver = grafana_apps_notifications_receiver_v1beta1.discord.spec.title
      matchers = [{ label = "category", type = "=", value = "security" }]
      continue = true
    }
  }
}
