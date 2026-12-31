# Owner: Pratik Pokhrel
# Date Created: 2026/12/30
# Description: AWS session stack, part 1 of 3. The network (VPC, public and private subnets, one NAT gateway) and
#              the bastion, the only SSH way in. Applied before 1-cluster, so the node's route to the internet
#              exists before the node boots, and destroyed after it. Bills by the hour (NAT gateway, bastion), so
#              it lives only for a work session. State stays local and is gitignored.
terraform {
  required_version = ">= 1.8"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile

  # Refuse to run against any other account, whatever credentials are active.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = "syncright"
      Stack     = "session"
      ManagedBy = "terraform"
    }
  }
}
