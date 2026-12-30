# Module versions are exact because the comments in this file were checked against those tags;
# raise them on purpose and re-check.

data "aws_availability_zones" "available" {
  state = "available"

  # Standard zones only, never a Local Zone.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # EKS needs subnets in at least two zones.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

# Public subnets only, so there is no NAT gateway (it bills by the hour). The node gets a public IPv4
# address so it can pull images; its security group still accepts nothing from the internet.
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = "10.20.0.0/16"
  azs  = local.azs

  public_subnets     = ["10.20.0.0/24", "10.20.1.0/24"]
  enable_nat_gateway = false

  map_public_ip_on_launch = true

  # The load balancer controller puts internet-facing load balancers into subnets with this tag.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.31.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  # Never drift into extended support (higher hourly rate) if the version ages out.
  upgrade_policy = {
    support_type = "STANDARD"
  }

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.public_subnets

  # From the internet the API answers only api_allowed_cidrs. The node reaches it privately inside the VPC.
  endpoint_public_access       = true
  endpoint_private_access      = true
  endpoint_public_access_cidrs = var.api_allowed_cidrs

  # Access entries only, no aws-auth ConfigMap. The identity running terraform becomes cluster admin.
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  # Pods get AWS permissions through EKS Pod Identity (pod-identity.tf), so no IAM OIDC provider.
  enable_irsa = false

  # No customer-managed KMS key (it bills monthly). EKS still envelope-encrypts all Kubernetes API data,
  # Secrets included, with an AWS owned key.
  create_kms_key    = false
  encryption_config = null

  # No control plane logs: CloudWatch bills per GB.
  enabled_log_types           = []
  create_cloudwatch_log_group = false

  # This module version installs no networking by itself, so every core add-on is listed here.
  # Each one takes the newest version that matches kubernetes_version.
  addons = {
    # The node becomes Ready only once networking is there, so these two go in before it.
    vpc-cni = {
      before_compute = true
      # Prefix delegation (a plan decision): the node gets pod addresses in blocks of 16, not one at a time.
      configuration_values = jsonencode({
        # Enforce Kubernetes NetworkPolicies (off by default in the VPC CNI); the app's default-deny rules
        # would otherwise be ignored.
        enableNetworkPolicy = "true"
        env = {
          ENABLE_PREFIX_DELEGATION = "true"
          WARM_PREFIX_TARGET       = "1"
        }
      })
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy = {}
    coredns    = {}
    # EBS volumes for Mongo. The add-on links its service account to the role in pod-identity.tf.
    aws-ebs-csi-driver = {
      pod_identity_association = [{
        role_arn        = module.ebs_csi_pod_identity.iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
    }
  }

  eks_managed_node_groups = {
    main = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.node_instance_type]
      capacity_type  = "ON_DEMAND"

      # One zone only: the EBS volumes for Mongo are zonal, so a replacement node must come up in
      # the same zone. The control plane still uses both subnets.
      subnet_ids = [module.vpc.public_subnets[0]]

      min_size     = 1
      max_size     = 1
      desired_size = 1

      # The module's defaults are kept on purpose: IMDSv2 only with a hop limit of 1, so pods on the pod
      # network cannot borrow the node's IAM role (host-network pods such as kube-proxy and the VPC CNI
      # still can); no SSH key; detailed monitoring off (it bills per instance).
    }
  }
}

# The app's load balancer uses this security group instead of the open one the controller would make. The aws
# overlay's LoadBalancerConfiguration names it (securityGroups: [syncright-alb]) and the controller looks the name
# up in this VPC, so neither the group's ID nor anyone's IP address is in Git: the addresses come from
# terraform.tfvars (gitignored). The controller still opens the node's security group to the load balancer
# (manageBackendSecurityGroupRules in the overlay). Delete the Gateway before destroying this stack, or the group
# is still in use (see "Teardown order" in ../README.md).
locals {
  site_allowed_cidrs = var.site_allowed_cidrs != null ? var.site_allowed_cidrs : var.api_allowed_cidrs
}

resource "aws_security_group" "alb" {
  name        = "${var.cluster_name}-alb"
  description = "Who may reach the app load balancer"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "HTTP, which only redirects to HTTPS"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = local.site_allowed_cidrs
  }

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = local.site_allowed_cidrs
  }

  egress {
    description = "To the app pods, which are the targets (pod IPs inside the VPC)"
    from_port   = 0
    to_port     = 65535
    protocol    = "tcp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  # The controller matches security group names against the Name tag.
  tags = {
    Name = "${var.cluster_name}-alb"
  }
}
