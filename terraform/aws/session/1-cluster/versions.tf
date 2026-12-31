# Owner: Pratik Pokhrel
# Date Created: 2026/12/25
# Last Date Modified: 2026/12/31
# Description: AWS session stack, part 2 of 3. The EKS cluster with its one node (in 0-network's private subnet)
#              and add-ons, and the IAM roles the in-cluster controllers use (EKS Pod Identity). Created at the start
#              of a work session, after ../0-network, and destroyed at the end, because it bills by the hour.
#              Part 3 (../2-platform) installs the controllers. State stays local and is gitignored.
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
