# Layer 3: the platform that already runs on the local cluster.
# Each release is written to match what `helm list -A` shows, then imported.
# Rule: Terraform never manages anything inside the syncright namespace.
# ArgoCD owns it.

resource "helm_release" "ingress_nginx" {
  name             = "ingress-nginx"
  namespace        = "ingress-nginx"
  create_namespace = true
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = "4.15.1"
  timeout          = 600

  set {
    name  = "controller.service.type"
    value = "NodePort"
  }
  set {
    name  = "controller.service.nodePorts.http"
    value = "30080"
  }
  set {
    name  = "controller.service.nodePorts.https"
    value = "30443"
  }
}

resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = true
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = "v1.21.2"
  timeout          = 600

  set {
    name  = "crds.enabled"
    value = "true"
  }
}

resource "helm_release" "sealed_secrets" {
  name       = "sealed-secrets"
  namespace  = "kube-system"
  repository = "https://bitnami.github.io/sealed-secrets"
  chart      = "sealed-secrets"
  version    = "2.20.0"
  timeout    = 600

  values = [file("${path.module}/../../platform/sealed-secrets-values.yaml")]
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.9.6"
  timeout          = 900 # the chart runs a pre-upgrade hook Job that is slow on a loaded worker

  values = [file("${path.module}/../../platform/argocd-values.yaml")]
}

resource "kubernetes_manifest" "selfsigned_issuer" {
  manifest = yamldecode(file("${path.module}/../../platform/issuer.yaml"))

  depends_on = [helm_release.cert_manager]
}
