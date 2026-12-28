output "installed" {
  description = "What this stack put into the cluster, for the session log."
  value = {
    gateway_api_crds       = var.gateway_api_version
    load_balancer_chart    = helm_release.aws_load_balancer_controller.version
    external_secrets_chart = helm_release.external_secrets.version
    external_dns_chart     = helm_release.external_dns.version
  }
}
