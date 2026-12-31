# The bastion: the only SSH way in. From the internet it answers only the guard's detected IP (and any extra
# addresses in ../access.tfvars), with a key, never a password. From it, SSH reaches the node, whose security
# group (1-cluster) accepts port 22 from this group only. Session Manager is the way in when the key or the
# IP fails: no key, no open port, and every session is logged in CloudTrail.

resource "aws_key_pair" "bastion" {
  key_name   = "${var.cluster_name}-bastion"
  public_key = trimspace(file(pathexpand(var.bastion_public_key_path)))
}

resource "aws_key_pair" "node" {
  key_name   = "${var.cluster_name}-node"
  public_key = trimspace(file(pathexpand(var.node_public_key_path)))
}

# The image must match the instance type's architecture (t4g is Arm).
data "aws_ec2_instance_type" "bastion" {
  instance_type = var.bastion_instance_type
}

# The latest Amazon Linux 2023 image, from AWS's public parameter. Every session builds a new bastion, so it
# always starts fully patched.
data "aws_ssm_parameter" "bastion_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${contains(data.aws_ec2_instance_type.bastion.supported_architectures, "arm64") ? "arm64" : "x86_64"}"
}

resource "aws_security_group" "bastion" {
  name        = "${var.cluster_name}-bastion"
  description = "SSH to the bastion from the allowed addresses only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "SSH from the allowed addresses"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = local.api_allowed_cidrs
  }

  egress {
    description = "SSH on to the node inside the VPC"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  egress {
    description = "HTTPS: Session Manager and package updates"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.cluster_name}-bastion"
  }

  lifecycle {
    precondition {
      condition     = length(local.api_allowed_cidrs) > 0
      error_message = "No allowed address: run this through scripts/aws-guard.ps1 (it passes your IP), or put your IP as x.x.x.x/32 in api_allowed_cidrs in ../access.tfvars."
    }
  }
}

# For Session Manager, through the AWS-managed AmazonSSMManagedInstanceCore policy. That policy also lets the
# instance read SSM parameters; this repo keeps its secrets in Secrets Manager.
resource "aws_iam_role" "bastion" {
  name = "${var.cluster_name}-bastion"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  name = "${var.cluster_name}-bastion"
  role = aws_iam_role.bastion.name
}

resource "aws_instance" "bastion" {
  ami                         = data.aws_ssm_parameter.bastion_ami.insecure_value
  instance_type               = var.bastion_instance_type
  subnet_id                   = module.vpc.public_subnets[0]
  vpc_security_group_ids      = [aws_security_group.bastion.id]
  associate_public_ip_address = true
  key_name                    = aws_key_pair.bastion.key_name
  iam_instance_profile        = aws_iam_instance_profile.bastion.name

  # Standard, not unlimited: a busy burstable instance slows down instead of billing surplus CPU credits.
  credit_specification {
    cpu_credits = "standard"
  }

  # IMDSv2 only, one hop: nothing but the instance itself can read its role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 8
    encrypted             = true
    delete_on_termination = true
  }

  # Amazon Linux 2023 already refuses passwords over SSH; this makes it explicit. Forwarding stays on
  # because ProxyJump to the node needs it.
  user_data_replace_on_change = true
  user_data                   = <<-EOT
    #!/bin/bash
    set -euo pipefail
    cat > /etc/ssh/sshd_config.d/00-bastion.conf <<'CONF'
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    X11Forwarding no
    AllowAgentForwarding no
    CONF
    systemctl restart sshd
  EOT

  tags = {
    Name = "${var.cluster_name}-bastion"
  }

  # A new Amazon Linux release mid-session must not replace the bastion (new public IP) on ip or a second
  # start. Each session still builds from the latest image.
  lifecycle {
    ignore_changes = [ami]
  }
}
