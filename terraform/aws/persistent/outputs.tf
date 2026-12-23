output "name_servers" {
  description = "Give these four to the registrar (see README). Until then the certificate cannot validate."
  value       = aws_route53_zone.main.name_servers
}

output "zone_id" {
  description = "Route 53 hosted zone ID, needed by the load balancer record in the session stack."
  value       = aws_route53_zone.main.zone_id
}

output "zone_name" {
  description = "The DNS name the zone answers for."
  value       = aws_route53_zone.main.name
}

output "app_hostname" {
  description = "The name users open and the certificate covers."
  value       = var.app_hostname
}

output "certificate_arn" {
  description = "Used by the load balancer. The ARN contains the AWS account ID, so keep it out of committed manifests."
  value       = aws_acm_certificate.app.arn
}

output "certificate_status" {
  description = "The status at the last apply or refresh. It is not live (and a refresh would drop a timed-out certificate from state): use the describe-certificate command in the README."
  value       = aws_acm_certificate.app.status
}

output "secret_arn" {
  description = "The empty secret. Type the values in the console. The ARN contains the AWS account ID, so keep it out of committed manifests."
  value       = aws_secretsmanager_secret.app.arn
}
