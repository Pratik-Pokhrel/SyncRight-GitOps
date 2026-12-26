# IAM roles for the in-cluster controllers. EKS Pod Identity hands each role to one service account in one
# namespace only, so no other pod can use it. The namespaces and service account names must match what
# 2-platform installs.

# Module versions are exact because the comments in this file were checked against those tags;
# raise them on purpose and re-check.

module "ebs_csi_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name = "${var.cluster_name}-ebs-csi"

  attach_aws_ebs_csi_policy = true

  # No association here: the aws-ebs-csi-driver add-on in main.tf creates it.
}

module "aws_lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name = "${var.cluster_name}-aws-lb-controller"

  # The module's policy is the controller's published v3.8.0 policy minus one NLB-only permission
  # (secretsmanager:CreateSecret, for QUIC connection-ID encryption on an NLB, unused by this ALB setup),
  # plus read-only wafv2:ListWebACLs.
  attach_aws_lb_controller_policy = true

  associations = {
    main = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

# The secret is created and kept by the persistent stack. Only its ARN is looked up here.
data "aws_secretsmanager_secret" "app" {
  name = var.secret_name
}

module "external_secrets_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.12.0"

  name = "${var.cluster_name}-external-secrets"

  # Read-only. It can read the value of this one secret and no other (it can still list secret and SSM parameter names).
  # The secret uses the AWS managed key, so no KMS permission is needed.
  attach_external_secrets_policy        = true
  external_secrets_secrets_manager_arns = [data.aws_secretsmanager_secret.app.arn]
  external_secrets_kms_decrypt_all_keys = false

  associations = {
    main = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-secrets"
      service_account = "external-secrets"
    }
  }
}
