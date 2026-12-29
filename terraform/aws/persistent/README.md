# AWS persistent stack

Created once and kept between work sessions: a Route 53 zone for `syncright.pokhrel.me`, a free ACM
certificate for that name, and an empty Secrets Manager secret. None of it has a meaningful hourly
charge: the hosted zone is about $0.50 a month and the secret about $0.40 a month (check the current
prices). The EKS cluster lives in a separate session stack that is destroyed after every work session.

## What it creates

| Resource | Purpose |
|---|---|
| Route 53 zone `syncright.pokhrel.me` | Holds the app's DNS records. ExternalDNS in the session stack writes the app's record here |
| CAA record | Only Amazon may issue certificates for the name |
| ACM certificate and its validation CNAME | TLS for the load balancer. DNS validated. ACM renews it while an AWS service uses it |
| Secrets Manager secret `syncright/app` | The app's secrets for EKS, read by External Secrets in the session stack |

Expect 5 resources in the first plan. The zone, certificate and secret have `prevent_destroy = true`.

## Requirements

- Terraform and the AWS CLI, with a named profile. The AWS provider (5.100) cannot read an `aws login`
  session directly, so Terraform uses a profile whose `credential_process` asks the CLI for the
  credentials.
- `terraform.tfvars` (gitignored), made from `terraform.tfvars.example`: the account ID (Terraform refuses
  any other account) and the profile name.

## Design notes

- **Sub-domain delegation.** The zone covers only `syncright.pokhrel.me`. The parent domain stays at its
  registrar, which gets four `NS` records for `syncright` pointing at the zone's name servers
  (`terraform output name_servers`). Nothing else at the registrar changes.
- **Certificate validation.** The certificate stays `PENDING_VALIDATION` until the delegation works. ACM
  gives up after 72 hours (`VALIDATION_TIMED_OUT`). The provider then treats the certificate as gone,
  so the next plan creates a new one and the old one has to be deleted by hand. This follows the
  provider's behaviour and has not been tested against a live account.
- **Secret values stay out of Terraform.** Terraform creates the secret empty and its values are set
  outside it, because anything passed through Terraform ends up in the state file in plain text. The
  keys are the ones in the base's `syncright-secrets`, plus three optional `SEED_ADMIN_*` keys for the
  admin seed Job in the `aws` overlay.
- **State.** State is local and gitignored, and is backed up outside the repo. If it is lost, the stack
  is brought back with temporary `import` blocks rather than a new apply, which would create a second
  zone with different name servers. Import blocks run inside a normal plan, so the certificate is read
  before the validation record's `for_each` needs it. The `terraform import` command cannot do that on an
  empty state. The import file holds ARNs with the account ID, so `terraform/**/imports.tf` is gitignored.
- **Teardown order.** The registrar's `NS` records are removed before the zone. A destroyed zone that is
  still delegated could be claimed by anyone who creates a zone with the same name. The session stack is
  destroyed before this one.
