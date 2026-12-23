variable "region" {
  description = "AWS region. The Free plan account is locked to Sydney. The certificate must be in the same region as the load balancer."
  type        = string
  default     = "ap-southeast-2"
}

variable "aws_profile" {
  description = "Named AWS CLI profile to use. Required, so the default profile can never decide which account is used. allowed_account_ids is a second guard."
  type        = string

  validation {
    condition     = length(trimspace(var.aws_profile)) > 0
    error_message = "aws_profile must be the name of a profile in your AWS CLI config, for example syncright."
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

variable "zone_name" {
  description = "The DNS name this Route 53 zone is responsible for. A delegated sub-domain keeps the rest of the domain at the registrar."
  type        = string
  default     = "syncright.pokhrel.me"

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.zone_name))
    error_message = "zone_name must be a lower-case DNS name such as syncright.example.com."
  }
}

variable "app_hostname" {
  description = "The name users open and the certificate covers. Must be the zone name or end with it."
  type        = string
  default     = "syncright.pokhrel.me"

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.app_hostname))
    error_message = "app_hostname must be a lower-case DNS name."
  }
}

variable "secret_name" {
  description = "Name of the empty Secrets Manager secret. The values are typed in by hand in the console, never in Terraform."
  type        = string
  default     = "syncright/app"
}

variable "secret_recovery_days" {
  description = "Days a deleted secret can still be restored (7 to 30). A secret name cannot be reused during this window."
  type        = number
  default     = 7

  validation {
    condition     = var.secret_recovery_days >= 7 && var.secret_recovery_days <= 30
    error_message = "secret_recovery_days must be between 7 and 30."
  }
}
