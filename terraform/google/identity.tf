# Lets pods sign in to Google without a stored key (Workload Identity Federation).
# Google checks a pod's token against the public keys that the issuer publishes.
# For now, only Wicek's broker may do that.
locals {
  wicek_subject = "system:serviceaccount:wicek:wicek-chart"
}

resource "google_project" "homelab" {
  name       = "Homelab"
  project_id = "xxczaki-homelab"
}

resource "google_project_service" "homelab" {
  for_each = toset([
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
  ])

  project            = google_project.homelab.project_id
  service            = each.key
  disable_on_destroy = false
}

resource "google_iam_workload_identity_pool" "homelab" {
  workload_identity_pool_id = "homelab-k3s"
  display_name              = "Homelab K3s"
}

resource "google_iam_workload_identity_pool_provider" "homelab" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.homelab.workload_identity_pool_id
  workload_identity_pool_provider_id = "homelab-k3s"
  display_name                       = "Homelab K3s"

  attribute_mapping   = { "google.subject" = "assertion.sub" }
  attribute_condition = "assertion.sub == '${local.wicek_subject}'"

  oidc {
    issuer_uri = "https://xxczaki.github.io/homelab"
  }
}

# The budget sheet is shared with this account
resource "google_service_account" "wicek_budget" {
  project      = "wicek-511922"
  account_id   = "wicek-budget"
  display_name = "wicek-budget"
  description  = "Wicek access to the personal budget spreadsheet"
}

resource "google_service_account_iam_member" "wicek_budget" {
  service_account_id = google_service_account.wicek_budget.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principal://iam.googleapis.com/${google_iam_workload_identity_pool.homelab.name}/subject/${local.wicek_subject}"
}
