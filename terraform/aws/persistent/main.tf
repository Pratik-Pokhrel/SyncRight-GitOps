locals {
  # The hostname has to live inside the zone, or the validation record and the app record
  # would be written to a zone that does not answer for that name.
  hostname_in_zone = var.app_hostname == var.zone_name || endswith(var.app_hostname, ".${var.zone_name}")
}

# The zone answers for zone_name. After the first apply, the four name servers in the output are
# given to the registrar (see README). Until then the certificate below stays PENDING_VALIDATION.
resource "aws_route53_zone" "main" {
  name    = var.zone_name
  comment = "SyncRight public zone (persistent stack)"

  lifecycle {
    # A recreated zone gets four new name servers, which breaks the hand-made delegation at the
    # registrar. To tear down on purpose, see "Teardown order" in the README.
    prevent_destroy = true

    precondition {
      condition     = local.hostname_in_zone
      error_message = "app_hostname must be equal to zone_name or a name below it."
    }
  }
}

# Only Amazon may issue certificates for this name. Without this record, a CAA record on the
# parent domain (if there is one) would apply instead and could block ACM.
resource "aws_route53_record" "caa" {
  zone_id = aws_route53_zone.main.zone_id
  name    = var.zone_name
  type    = "CAA"
  ttl     = 300
  records = ["0 issue \"amazon.com\""]
}

# Public certificate, free. ACM renews it by itself while it is in use by an AWS service (the load
# balancer, later) and its validation record still exists.
resource "aws_acm_certificate" "app" {
  domain_name       = var.app_hostname
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
    prevent_destroy       = true
  }
}

# The record ACM looks for to prove the name is ours.
resource "aws_route53_record" "cert_validation" {
  for_each = {
    for o in aws_acm_certificate.app.domain_validation_options : o.domain_name => {
      name   = o.resource_record_name
      type   = o.resource_record_type
      record = o.resource_record_value
    }
  }

  zone_id         = aws_route53_zone.main.zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 60
  allow_overwrite = true
}

# Deliberately no aws_acm_certificate_validation resource: it would make "apply" wait (up to
# 75 minutes) for a delegation that is done by hand at the registrar. Check the status instead:
#   aws acm describe-certificate --certificate-arn <arn> --profile <profile> --region <region> --query Certificate.Status
# ACM gives up after 72 hours (status VALIDATION_TIMED_OUT). The README says what happens then.

# An empty container. The app's secret values are typed in by hand in the console, so they never
# reach this state file. No aws_secretsmanager_secret_version on purpose.
resource "aws_secretsmanager_secret" "app" {
  name                    = var.secret_name
  description             = "SyncRight runtime secrets (values entered by hand)"
  recovery_window_in_days = var.secret_recovery_days

  lifecycle {
    prevent_destroy = true
  }
}
