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
    # Send traffic straight to pod IPs (the VPC CNI gives pods VPC addresses), not through node ports. The aws
    # overlay also sets ip per Service; this covers any Service it does not list.
    defaultTargetType = "ip"
  })]

  depends_on = [kubernetes_manifest.gateway_api_crds, kubernetes_manifest.gateway_api_policy]
}

# --- ExternalDNS --------------------------------------------------------------------------------------------
# Points the app's name in the Route 53 zone at the ALB, from the hostnames of the aws overlay's HTTPRoutes. The
# zone is made by the persistent stack; 1-cluster links an IAM role that may change only that zone to this
# service account. TXT records mark which names it owns, so it never touches the zone's other records (the CAA
# and certificate validation records).
data "aws_route53_zone" "app" {
  name         = var.zone_name
  private_zone = false
}

resource "helm_release" "external_dns" {
  name             = "external-dns"
  namespace        = "external-dns"
  create_namespace = true
  repository       = "https://kubernetes-sigs.github.io/external-dns/"
  chart            = "external-dns"
  version          = var.external_dns_chart_version

  values = [yamlencode({
    provider = { name = "aws" }
    # Only HTTPRoutes. The chart then grants read access to Gateways, HTTPRoutes and namespaces only.
    sources = ["gateway-httproute"]
    # sync also deletes a record once its HTTPRoute or Gateway is gone, so ending a session (delete the Gateway
    # first) leaves no record pointing at a deleted ALB. Required by the chart since 1.22.0.
    policy     = "sync"
    registry   = "txt"
    txtOwnerId = var.cluster_name
    # The app's name is the zone apex. Without a prefix the ownership TXT would be a-syncright.pokhrel.me, outside
    # the zone, so ExternalDNS could create the A record but never update or delete it. With this one it is
    # extdns-a.syncright.pokhrel.me (ExternalDNS docs/registry/txt.md, apex note). Never change it after the first
    # session: the docs say the old TXT records would be orphaned. %%{ is Terraform's escape for a literal %{.
    txtPrefix     = "extdns-%%{record_type}."
    domainFilters = [var.zone_name]
    extraArgs = {
      "aws-zone-type"  = "public"
      "zone-id-filter" = data.aws_route53_zone.app.zone_id
      # The ALB has no IPv6 address, so an AAAA alias would point nowhere.
      "exclude-record-types" = "AAAA"
    }
    # Pod Identity gives credentials but no region, and ExternalDNS has no region flag.
    env = [{ name = "AWS_DEFAULT_REGION", value = var.region }]
    serviceAccount = {
      create = true
      name   = "external-dns"
    }
  })]

  # It watches Gateways and HTTPRoutes, so their CRDs must exist first.
  depends_on = [kubernetes_manifest.gateway_api_crds]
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
