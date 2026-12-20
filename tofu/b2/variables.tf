variable "passphrase" {
  description = "State and plan encryption passphrase (tailnet OpenBao consumers/cloud-argo/tofu-b2/state-passphrase)."
  type        = string
  sensitive   = true
}
