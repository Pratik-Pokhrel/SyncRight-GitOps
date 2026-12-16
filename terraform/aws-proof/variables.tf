variable "region" {
  description = "AWS region. The Free plan account is locked to Sydney."
  type        = string
  default     = "ap-southeast-2"
}

variable "cluster_name" {
  type    = string
  default = "syncright-proof"
}

variable "kubernetes_version" {
  description = "Check supported versions first: aws eks describe-cluster-versions. An old version costs extra (extended support)."
  type        = string
  default     = "1.36"
}

variable "node_instance_type" {
  description = "The Free plan allows only a few EC2 types."
  type        = string
  default     = "m7i-flex.large"
}

variable "api_allowed_cidrs" {
  description = "Who may reach the cluster API. Use your own public IP as x.x.x.x/32, never 0.0.0.0/0."
  type        = list(string)

  validation {
    condition     = length(var.api_allowed_cidrs) > 0 && alltrue([for c in var.api_allowed_cidrs : can(cidrhost(c, 0)) && !strcontains(c, ":") && endswith(c, "/32")])
    error_message = "Every entry must be a single IP written as x.x.x.x/32."
  }
}

variable "account_id" {
  description = "The 12-digit AWS account this proof run must use. Set it in terraform.tfvars (gitignored)."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}
