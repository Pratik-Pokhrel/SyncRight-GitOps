data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

# Public subnets only, so there is no NAT gateway (it bills by the hour).
# Still billed while it runs: the EKS control plane (hourly), the node, and its public IPv4.
# Destroy as soon as the check is done, then confirm nothing is left (see README).
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.21"

  name = var.cluster_name
  cidr = "10.20.0.0/16"
  azs  = local.azs

  public_subnets     = ["10.20.0.0/24", "10.20.1.0/24"]
  enable_nat_gateway = false

  map_public_ip_on_launch = true

  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.37"

  cluster_name    = var.cluster_name
  cluster_version = var.kubernetes_version

  # Never drift into extended support (higher hourly rate) if the version ages out.
  cluster_upgrade_policy = {
    support_type = "STANDARD"
  }

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.public_subnets

  cluster_endpoint_public_access       = true
  cluster_endpoint_private_access      = true
  cluster_endpoint_public_access_cidrs = var.api_allowed_cidrs

  # The identity running terraform becomes cluster admin.
  enable_cluster_creator_admin_permissions = true

  # No KMS key (it bills monthly). Proof run only: the real cluster should encrypt secrets in etcd.
  create_kms_key            = false
  cluster_encryption_config = {}

  cluster_enabled_log_types   = []
  create_cloudwatch_log_group = false

  eks_managed_node_groups = {
    main = {
      instance_types    = [var.node_instance_type]
      min_size          = 1
      max_size          = 1
      desired_size      = 1
      enable_monitoring = false # detailed monitoring is billed per instance
    }
  }
}
