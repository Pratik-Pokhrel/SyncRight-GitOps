# Owner: Pratik Pokhrel
# Date Created: 2026/12/22
# Description: AWS persistent stack. Things that are created once and kept between work sessions:
#              the DNS zone, the TLS certificate and an empty secret. Nothing here has a meaningful hourly charge (under $1 a month).
#              State stays local and is gitignored (back it up outside the repo, see README).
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
  region  = var.region
  profile = var.aws_profile

  # Refuse to run against any other account, whatever credentials are active.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = "syncright"
      Stack     = "persistent"
      ManagedBy = "terraform"
    }
  }
}
