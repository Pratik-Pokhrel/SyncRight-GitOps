variable "region" {
  description = "AWS region. The Free plan account is locked to Sydney. Must match the persistent stack (zone, certificate, secret)."
  type        = string
  default     = "ap-southeast-2"
}

variable "aws_profile" {
  description = "Named AWS CLI profile to use: the syncright-tf bridge profile (see the persistent stack README). Required, so the default profile can never decide which account is used. allowed_account_ids is a second guard."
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
  description = "Name of the EKS cluster and its VPC. 2-platform must use the same name. overlays/aws/gateway.yaml names the ALB security group \"<cluster_name>-alb\" (syncright-alb), so it must match too."
  type        = string
  default     = "syncright"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}$", var.cluster_name))
    error_message = "cluster_name must start with a letter, use only lower-case letters, digits and hyphens, and be at most 19 characters (IAM role name prefixes are built from it)."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version (the laptop cluster runs 1.36). Check it is still in standard support: aws eks describe-cluster-versions --profile syncright --region ap-southeast-2. An old version costs extra (extended support)."
  type        = string
  default     = "1.36"
}

variable "node_instance_type" {
  description = "The Free plan allows only a few EC2 types. m7i-flex.large has 2 vCPU and 8 GiB."
  type        = string
  default     = "m7i-flex.large"
}

variable "api_allowed_cidrs" {
  description = "Who may reach the cluster API from the internet. Your own public IP as x.x.x.x/32, never 0.0.0.0/0. The laptop ArgoCD connects from the same IP."
  type        = list(string)

  validation {
    condition     = length(var.api_allowed_cidrs) > 0 && alltrue([for c in var.api_allowed_cidrs : can(cidrhost(c, 0)) && !strcontains(c, ":") && endswith(c, "/32")])
    error_message = "Every entry must be a single IP written as x.x.x.x/32."
  }
}

variable "site_allowed_cidrs" {
  description = "Who may open the app (the load balancer's ports 80 and 443). Unset means the same list as api_allowed_cidrs. Set [\"0.0.0.0/0\"] to open the site to everyone, for example for a demo."
  type        = list(string)
  default     = null

  validation {
    condition     = var.site_allowed_cidrs == null || (length(coalesce(var.site_allowed_cidrs, [])) > 0 && alltrue([for c in coalesce(var.site_allowed_cidrs, []) : can(cidrhost(c, 0)) && !strcontains(c, ":")]))
    error_message = "Use IPv4 CIDRs such as x.x.x.x/32, or leave it unset."
  }
}

variable "secret_name" {
  description = "Name of the Secrets Manager secret made by the persistent stack. External Secrets may read this secret's value and no other."
  type        = string
  default     = "syncright/app"
}

variable "zone_name" {
  description = "Route 53 zone made by the persistent stack. ExternalDNS may change records in this zone and no other. 2-platform must use the same name."
  type        = string
  default     = "syncright.pokhrel.me"
}
