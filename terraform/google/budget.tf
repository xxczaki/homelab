# Secret Manager should cost less than €1 a month, so I want an email if it gets
# well above that. This only sends alerts, it does not stop the spending.
resource "google_billing_budget" "homelab" {
  provider = google.budget

  # Read from the project, so that the ID stays out of this repository
  billing_account = google_project.homelab.billing_account
  display_name    = "Homelab"

  amount {
    specified_amount {
      currency_code = "EUR"
      units         = "5"
    }
  }

  # At €2.50 and €5. Billing admins, so only me, get the emails by default.
  threshold_rules {
    threshold_percent = 0.5
  }

  threshold_rules {
    threshold_percent = 1
  }

  depends_on = [google_project_service.homelab]
}
