terraform {
  # Same bucket and encryption as terraform/grafana
  backend "s3" {
    bucket = "homelab-xxczaki-tofu-state"
    key    = "google/terraform.tfstate"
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
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
  }
}

# Run by hand with a short-lived token from gcloud, so that CI has no access to
# the Google account
provider "google" {
  project = "xxczaki-homelab"
}

# The budgets API wants to know which project a request from a user belongs to
provider "google" {
  alias                 = "budget"
  project               = "xxczaki-homelab"
  billing_project       = "xxczaki-homelab"
  user_project_override = true
}

variable "state_passphrase" {
  description = "Passphrase for OpenTofu state and plan encryption"
  type        = string
  sensitive   = true
}
