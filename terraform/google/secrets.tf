# The secrets that External Secrets copies into the cluster, and the namespace that
# may read each one. Only the empty secret is created here. I add the value by
# hand, so it never ends up in the state.
locals {
  secrets = {
    oncall-heartbeat = "monitoring"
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
