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
  # The ALB and the EKS control plane each need subnets in at least two zones.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  # The guard's detected IP plus any extra addresses from ../access.tfvars.
  api_allowed_cidrs = distinct(concat(var.detected_ip == null ? [] : ["${var.detected_ip}/32"], var.api_allowed_cidrs))
}

# Public subnets: the ALB (both zones), the NAT gateway and the bastion (first zone).
# Private subnets: the EKS control plane's network interfaces (both zones) and the node (first zone only, the
# same zone as the NAT gateway, so its traffic pays no cross-zone charge, and as Mongo's zonal EBS volume).
# The private subnets are /22 so prefix delegation (blocks of 16 pod addresses) never runs short.
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = "10.20.0.0/16"
  azs  = local.azs

  public_subnets  = ["10.20.0.0/24", "10.20.1.0/24"]
  private_subnets = ["10.20.4.0/22", "10.20.8.0/22"]

  # One NAT gateway in the first zone, and one private route table, shared by both private subnets, that sends
  # internet traffic through it. A production setup has one per zone so a zone outage cannot cut every node
  # off; one is enough for a lab.
  enable_nat_gateway = true
  single_nat_gateway = true

  # Only the bastion asks for a public address (associate_public_ip_address in bastion.tf).
  map_public_ip_on_launch = false

  # The load balancer controller puts internet-facing load balancers into subnets tagged elb and internal
  # ones into subnets tagged internal-elb.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
  }
  # 1-cluster puts the node into the subnet with this tag.
  private_subnet_tags_per_az = {
    (local.azs[0]) = { "syncright/node-subnet" = "true" }
  }
}
