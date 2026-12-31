# Module versions are exact because the comments in this file were checked against those tags;
# raise them on purpose and re-check.

# The network and the bastion come from ../0-network, applied first. Looking them up here stops the plan before
# anything changes if 0-network is missing. The lookups do not check the NAT gateway's route: the guard does
# (Test-Network) before applying this folder, because the node pulls its images through it, and a node that
# boots without it never joins.
data "aws_vpc" "session" {
  tags = {
    Name = var.cluster_name
  }
}

data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.session.id]
  }

  tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# One zone only for the node: the EBS volumes for Mongo are zonal, so a replacement node must come up in the
# same zone. 0-network tags this subnet; it is in the NAT gateway's zone.
data "aws_subnet" "node" {
  vpc_id = data.aws_vpc.session.id

  tags = {
    "syncright/node-subnet" = "true"
  }
}

data "aws_security_group" "bastion" {
  vpc_id = data.aws_vpc.session.id
  name   = "${var.cluster_name}-bastion"
}

data "aws_key_pair" "node" {
  key_name = "${var.cluster_name}-node"
}

locals {
  # The guard's detected IP plus any extra addresses from ../access.tfvars.
  api_allowed_cidrs = distinct(concat(var.detected_ip == null ? [] : ["${var.detected_ip}/32"], var.api_allowed_cidrs))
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

  # The control plane's network interfaces go into the private subnets (both zones; EKS needs two).
  vpc_id     = data.aws_vpc.session.id
  subnet_ids = sort(data.aws_subnets.private.ids)

  # From the internet the API answers only the allowed addresses. The node reaches it privately inside the VPC.
  endpoint_public_access       = true
  endpoint_private_access      = true
  endpoint_public_access_cidrs = local.api_allowed_cidrs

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

      # Private subnet, no public IP: the node reaches the internet through the NAT gateway and cannot be
      # reached from it.
      subnet_ids = [data.aws_subnet.node.id]

      min_size     = 1
      max_size     = 1
      desired_size = 1

      # SSH only from the bastion. The key is set in the module's launch template (key_name), not with
      # remote_access, which opens port 22 to 0.0.0.0/0 when no source security group is given. The rule
      # names the bastion's security group, never an address range.
      key_name = data.aws_key_pair.node.key_name
      security_group_ingress_rules = {
        ssh_from_bastion = {
          description                  = "SSH from the bastion only"
          from_port                    = 22
          to_port                      = 22
          ip_protocol                  = "tcp"
          referenced_security_group_id = data.aws_security_group.bastion.id
        }
      }

      # Session Manager, the way in when the key or the bastion fails.
      iam_role_additional_policies = {
        ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
      }

      # The module's other defaults are kept on purpose: IMDSv2 only with a hop limit of 1, so pods on the
      # pod network cannot borrow the node's IAM role (host-network pods such as kube-proxy and the VPC CNI
      # still can); detailed monitoring off (it bills per instance).
    }
  }
}

# The app's load balancer uses this security group instead of the open one the controller would make. The aws
# overlay's LoadBalancerConfiguration names it (securityGroups: [syncright-alb]) and the controller looks the name
# up in this VPC, so neither the group's ID nor anyone's IP address is in Git: the addresses come from the guard
# (detected_ip) and ../access.tfvars (gitignored). The controller still opens the node's security group to the
# load balancer (manageBackendSecurityGroupRules in the overlay). Delete the Gateway before destroying this
# stack, or the group is still in use (see "Teardown order" in ../README.md).
locals {
  site_allowed_cidrs = var.site_allowed_cidrs != null ? var.site_allowed_cidrs : local.api_allowed_cidrs
}

resource "aws_security_group" "alb" {
  name        = "${var.cluster_name}-alb"
  description = "Who may reach the app load balancer"
  vpc_id      = data.aws_vpc.session.id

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
    cidr_blocks = [data.aws_vpc.session.cidr_block]
  }

  # The controller matches security group names against the Name tag.
  tags = {
    Name = "${var.cluster_name}-alb"
  }

  lifecycle {
    precondition {
      condition     = length(local.site_allowed_cidrs) > 0
      error_message = "No allowed address for the site: run this through scripts/aws-guard.ps1 (it passes your IP), or set site_allowed_cidrs or api_allowed_cidrs in ../access.tfvars."
    }
    # For the cluster API, checked here because a module call takes no precondition: with an empty list EKS
    # opens the public endpoint to 0.0.0.0/0, even when site_allowed_cidrs is set.
    precondition {
      condition     = length(local.api_allowed_cidrs) > 0
      error_message = "No allowed address for the cluster API: run this through scripts/aws-guard.ps1 (it passes your IP), or put your IP as x.x.x.x/32 in api_allowed_cidrs in ../access.tfvars."
    }
  }
}
