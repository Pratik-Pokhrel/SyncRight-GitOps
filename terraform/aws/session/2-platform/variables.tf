variable "region" {
  description = "AWS region. Must match 1-cluster."
  type        = string
  default     = "ap-southeast-2"
}

variable "aws_profile" {
  description = "Named AWS CLI profile to use: the syncright-tf bridge profile, as in 1-cluster. Also used to get the cluster token."
  type        = string

  validation {
    condition     = length(trimspace(var.aws_profile)) > 0
    error_message = "aws_profile must be the name of a profile in your AWS CLI config, for example syncright-tf."
  }
}

variable "account_id" {
  description = "The 12-digit AWS account this stack must use. Set it in terraform.tfvars (gitignored)."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "cluster_name" {
  description = "Name of the EKS cluster made by 1-cluster."
  type        = string
  default     = "syncright"
}

variable "gateway_api_version" {
  description = "Gateway API release whose standard CRDs are installed. The load balancer controller v3.8.0 is built against v1.6.0."
  type        = string
  default     = "v1.6.0"
}

variable "gateway_api_sha256" {
  description = "SHA-256 of that release's standard-install.yaml. Change it together with gateway_api_version (see the session README)."
  type        = string
  default     = "a557172e8348f758479e9ee4000bbbb4b4aa48302a6b73461823ea5349bad56d"

  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.gateway_api_sha256))
    error_message = "gateway_api_sha256 must be 64 lower-case hex characters."
  }
}

variable "lbc_chart_version" {
  description = "aws-load-balancer-controller Helm chart. Chart 3.8.0 installs controller v3.8.0."
  type        = string
  default     = "3.8.0"
}

variable "external_secrets_chart_version" {
  description = "external-secrets Helm chart. Chart 3.0.0 installs operator v3.0.0."
  type        = string
  default     = "3.0.0"
}

variable "zone_name" {
  description = "Route 53 zone made by the persistent stack, the only zone ExternalDNS manages. Must match 1-cluster."
  type        = string
  default     = "syncright.pokhrel.me"
}

variable "external_dns_chart_version" {
  description = "external-dns Helm chart. Chart 1.24.0 installs ExternalDNS v0.24.0."
  type        = string
  default     = "1.24.0"
}
