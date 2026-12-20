terraform {
  required_version = ">= 1.8.0"
  required_providers {
    b2    = { source = "backblaze/b2", version = "~> 0.15.0" }
    vault = { source = "hashicorp/vault", version = "~> 5.14" }
  }
  backend "s3" {
    key                         = "cloud-argo/b2.tfstate"
    region                      = "us-east-1"
    use_path_style              = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
    use_lockfile                = true
  }
  encryption {
    key_provider "pbkdf2" "pass" { passphrase = var.passphrase }
    method "aes_gcm" "main" { keys = key_provider.pbkdf2.pass }
    state {
      method   = method.aes_gcm.main
      enforced = true
    }
    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}
