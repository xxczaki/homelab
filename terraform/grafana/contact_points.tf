resource "grafana_apps_notifications_receiver_v1beta1" "oncall" {
  options {
    overwrite = true
  }

  metadata {
    uid = "ec45spj8xucj4557krbqqgf2o"
  }
  spec {
    title = "Grafana OnCall"

    oncall_v1 {
      max_alerts = 0
      uid        = "cg7cc29q22eioe"
      url        = sensitive(grafana_oncall_integration.alerting.link)
    }
  }
}

resource "grafana_apps_notifications_receiver_v1beta1" "discord" {
  options {
    overwrite = true
  }

  metadata {
    uid = "dzv41hbfc63cbu9lmgbhepmnd"
  }
  spec {
    title = "Discord"

    discord_v1 {
      use_discord_username = false
      uid                  = "dg7cc27oj203kc"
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
  options {
    overwrite = true
  }

  metadata {
    uid = "ekcmko70m1fht6wvd919rigw8"
  }
  spec {
    title = "Wicek"

    webhook_v1 {
      max_alerts                = 0
      uid                       = "dg7cc28f0z85ce"
      url                       = "https://wicek-webhooks.tail12a84.ts.net/hooks/grafana"
      authorization_scheme      = "Bearer"
      authorization_credentials = var.wicek_webhook_token
    }
  }
}
