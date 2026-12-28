# Owner: Pratik Pokhrel
# Date Created: 2026/12/25
# Description: AWS session stack, part 2 of 2. Installs into the cluster made by ../1-cluster: the Gateway API CRDs,
#              the AWS Load Balancer Controller, the External Secrets Operator and ExternalDNS. It is a separate stack
#              because the Kubernetes provider must reach the cluster while planning, so it cannot plan in the run
#              that creates the cluster. Apply after 1-cluster, destroy before it. State stays local and is gitignored.
terraform {
  # Provider-defined functions (manifest_decode_multi) need Terraform 1.8 or later.
  required_version = ">= 1.8"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.3"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.6"
    }
  }
}

# Only reads (the cluster's address and VPC, and the Route 53 zone). Nothing in AWS is created by this stack.
provider "aws" {
  region  = var.region
  profile = var.aws_profile

  # Refuse to run against any other account, whatever credentials are active.
  allowed_account_ids = [var.account_id]
}

# Both providers get a short-lived token from the AWS CLI on every run, with the same profile as above.
# --output json guards against a profile whose default output format is text or table.
provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region, "--profile", var.aws_profile, "--output", "json"]
  }
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region, "--profile", var.aws_profile, "--output", "json"]
    }
  }
}
