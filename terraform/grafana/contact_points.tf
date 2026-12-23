resource "grafana_apps_notifications_receiver_v1beta1" "oncall" {
  metadata {
    uid = "oncall"
  }
  spec {
    title = "Grafana OnCall"

    oncall_v1 {
      max_alerts = 0
      uid        = "oncall-irm"
      url        = sensitive(grafana_oncall_integration.alerting.link)
    }
  }
}

resource "grafana_apps_notifications_receiver_v1beta1" "discord" {
  metadata {
    uid = "discord"
  }
  spec {
    title = "Discord"

    discord_v1 {
      # Links to the alert list. Without a title, Grafana prints every label here.
      title                = "Open in Grafana"
      use_discord_username = false
      uid                  = "discord-webhook"
      url                  = var.discord_webhook_url
      message              = <<-EOT
          {{ range .Alerts }}
          **{{ .Status | toUpper }}** {{ .Labels.alertname }}
          {{ .Annotations.summary }}
          {{ end }}
        EOT
    }
  }
}

# Wicek triages newly firing alerts (cluster, Alloy, network) and DMs the findings.
resource "grafana_apps_notifications_receiver_v1beta1" "wicek" {
  metadata {
    uid = "wicek"
  }
  spec {
    title = "Wicek"

    webhook_v1 {
      max_alerts                = 0
      uid                       = "wicek-webhook"
      url                       = "https://wicek-webhooks.tail12a84.ts.net/hooks/grafana"
      authorization_scheme      = "Bearer"
      authorization_credentials = var.wicek_webhook_token
    }
  }
}
