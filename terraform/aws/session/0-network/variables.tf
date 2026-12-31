variable "region" {
  description = "AWS region. The Free plan account is locked to Sydney. Must match 1-cluster."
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
  description = "Names the VPC, the bastion and the key pairs. 1-cluster finds them by this name, so it must use the same one."
  type        = string
  default     = "syncright"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}$", var.cluster_name))
    error_message = "cluster_name must start with a letter, use only lower-case letters, digits and hyphens, and be at most 19 characters."
  }
}

variable "detected_ip" {
  description = "The caller's public IPv4 address, passed by scripts/aws-guard.ps1 with -var. Never put it in a file. Added to api_allowed_cidrs as a /32."
  type        = string
  default     = null

  validation {
    condition     = var.detected_ip == null || (var.detected_ip != "" && can(cidrhost("${coalesce(var.detected_ip, "0.0.0.0")}/32", 0)) && !strcontains(coalesce(var.detected_ip, "0.0.0.0"), ":"))
    error_message = "detected_ip must be a single IPv4 address such as 203.0.113.10."
  }
}

variable "api_allowed_cidrs" {
  description = "Extra addresses that may reach the bastion's SSH port (and, in 1-cluster, the cluster API), as x.x.x.x/32. Set in ../access.tfvars (gitignored). Needed only when the guard cannot detect your IP."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.api_allowed_cidrs : can(cidrhost(c, 0)) && !strcontains(c, ":") && endswith(c, "/32")])
    error_message = "Every entry must be a single IP written as x.x.x.x/32."
  }
}

variable "site_allowed_cidrs" {
  description = "Not used here. Declared so the shared ../access.tfvars loads without a warning; 1-cluster uses it."
  type        = list(string)
  default     = null
}

variable "bastion_instance_type" {
  description = "The Free plan allows only a few EC2 types. t4g.micro (Arm, 2 vCPU, 1 GiB) is the cheapest of them and plenty for an SSH relay. The image follows the type's architecture."
  type        = string
  default     = "t4g.micro"
}

variable "bastion_public_key_path" {
  description = "Public half of the bastion's SSH key (ed25519), made once with ssh-keygen. Only the public key reaches Terraform; the private key never leaves this PC."
  type        = string
  default     = "~/.ssh/syncright-bastion.pub"

  validation {
    condition     = fileexists(pathexpand(var.bastion_public_key_path)) && startswith(trimspace(file(pathexpand(var.bastion_public_key_path))), "ssh-ed25519 ")
    error_message = "No ed25519 public key at bastion_public_key_path. Make it with: ssh-keygen -t ed25519 -f $HOME\\.ssh\\syncright-bastion"
  }
}

variable "node_public_key_path" {
  description = "Public half of the node's SSH key (ed25519), made once with ssh-keygen. 1-cluster gives the key pair's name to the node."
  type        = string
  default     = "~/.ssh/syncright-node.pub"

  validation {
    condition     = fileexists(pathexpand(var.node_public_key_path)) && startswith(trimspace(file(pathexpand(var.node_public_key_path))), "ssh-ed25519 ")
    error_message = "No ed25519 public key at node_public_key_path. Make it with: ssh-keygen -t ed25519 -f $HOME\\.ssh\\syncright-node"
  }
}
