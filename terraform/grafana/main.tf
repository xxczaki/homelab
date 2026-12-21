terraform {
  required_version = ">= 1.17.3"

  # State lives in a private Backblaze B2 bucket. B2 credentials come from
  # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (1Password "Homelab CI" vault).
  backend "s3" {
    bucket = "homelab-xxczaki-tofu-state"
    key    = "grafana/terraform.tfstate"
    region = "eu-central-003"

    endpoints = {
      s3 = "https://s3.eu-central-003.backblazeb2.com"
    }

    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }

  # State and plans are encrypted client-side (AES-256-GCM) before they leave
  # the runner, so neither B2 nor the TLS link to it ever sees the secrets in
  # state. Symmetric crypto, so this also holds up against a future quantum
  # computer.
  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.main
    }

    state {
      method   = method.aes_gcm.main
      enforced = true
    }

    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }

  required_providers {
    grafana = {
      source  = "grafana/grafana"
      version = "~> 5.3"
    }
  }
}

provider "grafana" {
  stack_id = 1136568
  url      = var.grafana_url
  auth     = var.grafana_sa_token

  oncall_url          = "https://oncall-prod-eu-west-0.grafana.net/oncall"
  oncall_access_token = var.oncall_access_token
}
