# Owner: Pratik Pokhrel
# AWS proof run: does this Free plan account allow an EKS cluster at all?
# Throwaway. Create, look, destroy. State stays local and is gitignored.
terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.100"
    }
  }
}

provider "aws" {
  region = var.region

  # Refuse to run against any other account, whatever credentials are active.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = "syncright"
      Purpose   = "eks-proof-run"
      ManagedBy = "terraform"
    }
  }
}
