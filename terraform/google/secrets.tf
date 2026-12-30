# The secrets that External Secrets copies into the cluster, and the namespace that
# may read each one. Only the empty secret is created here. I add the value by
# hand, so it never ends up in the state.
locals {
  secrets = {
    argocd-secret              = "argo-cd"
    discord-bot                = "discord-bot"
    grafana-cloud-logs         = "monitoring"
    grafana-cloud-metrics      = "monitoring"
    grafana-cloud-traces       = "monitoring"
    longhorn-backblaze-b2      = "longhorn"
    longhorn-volume-encryption = "longhorn"
    oncall-heartbeat           = "monitoring"
    tsidp-authkey              = "tsidp"
    wicek-enable-banking       = "wicek"
    wicek-github-app           = "wicek"
    wicek-grafana-cloud        = "wicek"
    wicek-home-assistant       = "wicek"
    wicek-home-assistant-ssh   = "wicek"
    wicek-icloud               = "wicek"
    wicek-logins               = "wicek"
    wicek-secrets              = "wicek"
    wicek-unifi                = "wicek"
  }
}

resource "google_secret_manager_secret" "cluster" {
  for_each = local.secrets

  secret_id           = each.key
  deletion_protection = true

  replication {
    auto {}
  }

  depends_on = [google_project_service.homelab]
}

resource "google_secret_manager_secret_iam_member" "cluster" {
  for_each = local.secrets

  secret_id = google_secret_manager_secret.cluster[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "principal://iam.googleapis.com/${google_iam_workload_identity_pool.homelab.name}/subject/${local.external_secrets_subjects[each.value]}"
}
