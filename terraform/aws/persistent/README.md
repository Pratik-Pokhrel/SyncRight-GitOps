# AWS persistent stack

Created once and kept between work sessions: a Route 53 zone for `syncright.pokhrel.me`, a free ACM
certificate for that name, and an empty Secrets Manager secret. None of it has a meaningful hourly
charge: the hosted zone is about $0.50 a month and the secret about $0.40 a month (check the current
prices). The EKS cluster lives in a separate session stack that is destroyed after every work session.

## Run it (on Windows, in this folder)

1. Check the account with the named profile:
   `aws sts get-caller-identity --profile syncright --region ap-southeast-2` must show the account you
   expect. Always pass `--profile` and `--region`, never rely on the default.
2. Terraform's AWS provider (5.100) cannot read an `aws login` session: `terraform plan` fails with
   "No valid credential sources found". Once per machine, add a bridge profile that asks the CLI for
   the credentials:
   ```powershell
   Add-Content -Path "$env:USERPROFILE\.aws\config" -Value "`n[profile syncright-tf]`nregion = ap-southeast-2`ncredential_process = aws configure export-credentials --profile syncright --format process"
   ```
   Check it with `aws sts get-caller-identity --profile syncright-tf --region ap-southeast-2` and use
   `syncright-tf` as the profile in `terraform.tfvars`. When the session expires, run
   `aws login --profile syncright` again; the bridge profile follows it.
3. Copy `terraform.tfvars.example` to `terraform.tfvars` and put the 12-digit account ID and the
   profile name in it.
4. `terraform init`
5. `terraform plan`, and read it. Expect 5 resources to add: 1 zone, 1 CAA record,
   1 certificate, 1 validation record, 1 secret. It must not change or destroy anything.
6. `terraform apply`
7. `terraform output name_servers` prints four names (also `terraform output -raw certificate_arn`).

## Delegate the name at the registrar (Namecheap)

The zone covers only `syncright.pokhrel.me`, so the rest of `pokhrel.me` stays at Namecheap.

1. Namecheap, Domain List, Manage `pokhrel.me`, **Advanced DNS**.
2. Add four records: type `NS Record`, host `syncright`, value one of the four names each time
   (without a trailing dot if Namecheap rejects it), TTL Automatic.
3. Do NOT change the domain's **Nameservers** setting and do not touch the other records (the
   portfolio at `pratik.pokhrel.me` keeps working). Only the four `syncright` NS records are added.
   If Namecheap refuses NS records for a sub-domain, stop and ask before trying anything else.
4. Check the delegation: `nslookup -type=NS syncright.pokhrel.me` should show the four AWS names (it can take
   minutes to hours).

## Wait for the certificate

`aws acm describe-certificate --certificate-arn <arn> --profile syncright --region ap-southeast-2 --query Certificate.Status`
(take the ARN from `terraform output -raw certificate_arn`). It changes from `PENDING_VALIDATION` to
`ISSUED`, usually within minutes of working delegation, and it can take up to a few hours.

**Deadline:** ACM stops trying after 72 hours and the status becomes `VALIDATION_TIMED_OUT`. The AWS
provider then treats the certificate as gone, so the next `terraform plan` proposes to create a new one.
(This follows the provider's behaviour; it is not tested against a live account.) What to do:

1. **First** note the old ARN: `terraform output -raw certificate_arn`, and check with `aws acm describe-certificate`
   (as above) that its status really is `VALIDATION_TIMED_OUT`. After the next apply that ARN is no
   longer in Terraform's output.
2. Once the delegation works (`nslookup -type=NS syncright.pokhrel.me` shows the four AWS names), run
   `terraform plan`, read it, then `terraform apply`.
3. Delete the dead certificate by hand:
   `aws acm delete-certificate --certificate-arn <old arn> --profile syncright --region ap-southeast-2`

## Put the secret values in by hand

AWS console, Secrets Manager, `syncright/app`, **Retrieve secret value / Set secret value**, plain text
or key/value. The keys the app needs are the ones in the cluster's `syncright-secrets` Secret (never
type them into Terraform: they would be stored in the state file).

## State

State is local and gitignored. Copy `terraform.tfstate` somewhere outside the repo after every apply.
Losing it leaves the zone, certificate and secret orphaned in the account. Do not simply re-apply:
that would create a second zone with different name servers. Import instead, with temporary import blocks (they run inside a normal plan, so the certificate is read
before the validation record's `for_each` needs it; the `terraform import` command cannot do that on an
empty state). Find the IDs in the console or with the AWS CLI, always with `--profile syncright --region ap-southeast-2`.

1. Create `imports.tf` next to `main.tf` with five blocks (it is gitignored, because the ARNs contain
   the account ID; never commit it):
   ```hcl
   import {
     to = aws_route53_zone.main
     id = "<zone id>"
   }
   import {
     to = aws_acm_certificate.app
     id = "<certificate arn>"
   }
   import {
     to = aws_route53_record.caa
     id = "<zone id>_syncright.pokhrel.me_CAA"
   }
   import {
     to = aws_route53_record.cert_validation["syncright.pokhrel.me"]
     id = "<zone id>_<validation record name>_CNAME" # name: see the note below
   }
   import {
     to = aws_secretsmanager_secret.app
     id = "<secret arn>"
   }
   ```
2. `terraform plan`. Expect "5 to import, 0 to add, 0 to destroy" (small in-place updates, for example
   `recovery_window_in_days`, are normal).
3. `terraform apply`, then delete `imports.tf`.

Note on the validation record ID: ACM's record name starts with an underscore and the console shows a
trailing dot. Drop the dot and keep the underscore, so the ID has two underscores in a row, for example
`Z123ABC__0a1b2c.syncright.pokhrel.me_CNAME`.

This sequence is untested.

## Tearing down (end of the project only)

Order matters. Destroying the zone first would leave the registrar's NS records pointing at name
servers that no longer answer for the name, which anyone could then claim by creating a zone with the
same name.

1. Make sure the session stack is gone.
2. At Namecheap, delete the four `syncright` NS records. Wait for their TTL, then ask the parent zone
   directly (a normal lookup may still show cached AWS names for up to two days): run
   `nslookup -type=NS pokhrel.me`, take one of the servers it names, then
   `nslookup -type=NS syncright.pokhrel.me <that server>`. It must no longer list AWS names.
3. Remove the three `prevent_destroy = true` lines (zone, certificate, secret) and run
   `terraform destroy`.
4. The secret stays recoverable for `secret_recovery_days` and its name cannot be reused meanwhile.
5. Do this before the account lapses, not after (the date is in your private notes).
