# The cluster made by 1-cluster. The plan stops here, before anything changes, if it does not exist.
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

# --- Gateway API CRDs ---------------------------------------------------------------------------------------
# The load balancer controller switches on its Gateway API support only if these CRDs exist when it starts,
# so they go in first. The file is the pinned upstream release, checked against a known SHA-256 before
# anything is applied.
data "http" "gateway_api" {
  url = "https://github.com/kubernetes-sigs/gateway-api/releases/download/${var.gateway_api_version}/standard-install.yaml"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && sha256(self.response_body) == var.gateway_api_sha256
      error_message = "standard-install.yaml did not download, or its SHA-256 is not gateway_api_sha256. Nothing was applied."
    }
  }
}

locals {
  # 10 CRDs, plus a ValidatingAdmissionPolicy and its binding that refuse experimental-channel CRDs over
  # these standard ones, and Gateway API CRDs older than v1.6.0. Its pattern also blocks v1.5.x, although
  # its message says v1.5.0.
  # The file's licence header decodes as an empty document, which the function skips.
  gateway_api_objects = {
    for m in provider::kubernetes::manifest_decode_multi(data.http.gateway_api.response_body) :
    "${m.kind}/${m.metadata.name}" => m
  }
  gateway_api_crds   = { for k, m in local.gateway_api_objects : k => m if m.kind == "CustomResourceDefinition" }
  gateway_api_others = { for k, m in local.gateway_api_objects : k => m if m.kind != "CustomResourceDefinition" }
}

resource "kubernetes_manifest" "gateway_api_crds" {
  for_each = local.gateway_api_crds

  manifest = each.value

  wait {
    condition {
      type   = "Established"
      status = "True"
    }
  }
}

resource "kubernetes_manifest" "gateway_api_policy" {
  for_each = local.gateway_api_others

  manifest = each.value

  depends_on = [kubernetes_manifest.gateway_api_crds]
}

# --- AWS Load Balancer Controller ---------------------------------------------------------------------------
# Turns the Gateway API objects (they come later with the aws overlay) into an ALB. 1-cluster links its IAM
# role to this service account.
resource "helm_release" "aws_load_balancer_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.lbc_chart_version

  values = [yamlencode({
    clusterName = var.cluster_name
    # Set explicitly because the controller's pod cannot reach the instance metadata service (hop limit 1 on the node).
    region = var.region
    vpcId  = data.aws_eks_cluster.this.vpc_config[0].vpc_id
    # One node, so one replica.
    replicaCount = 1
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }
    # Only Gateway API is used. This webhook would also intercept every new Service (failure policy Fail),
    # so no Service could be created while the controller is down.
    enableServiceMutatorWebhook = false
  })]

  depends_on = [kubernetes_manifest.gateway_api_crds, kubernetes_manifest.gateway_api_policy]
}

# --- External Secrets Operator ------------------------------------------------------------------------------
# Copies values from the Secrets Manager secret into Kubernetes Secrets (the ExternalSecret objects come with
# the aws overlay). 1-cluster links its read-only IAM role to this service account.
resource "helm_release" "external_secrets" {
  name             = "external-secrets"
  namespace        = "external-secrets"
  create_namespace = true
  repository       = "https://charts.external-secrets.io"
  chart            = "external-secrets"
  version          = var.external_secrets_chart_version

  values = [yamlencode({
    installCRDs = true
    serviceAccount = {
      create = true
      name   = "external-secrets"
    }
  })]
}
