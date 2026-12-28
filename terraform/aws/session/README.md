# AWS session stack

The EKS cluster that runs SyncRight on AWS. It is created at the start of a work session and destroyed at
the end, because it bills by the hour while it exists (about $0.23 an hour from the credits before the
`aws` overlay adds the load balancer: control plane $0.10, the m7i-flex.large node $0.1197 at the Sydney
price of 2026-12-24, its public IPv4 address $0.005, and a little for its disk). The load balancer adds a
few cents an hour. The plan's figure of about $0.24 already includes the load balancer but assumed a lower
node price. The zone, certificate and secret are in the persistent stack and stay.

**Status (2026-12-27):** tested end to end in one session without the app: `1-cluster` created 54
resources (the node was `Ready` about 10 minutes in), `2-platform` created 14 (External Secrets took
about 2.5 minutes), every check in step 5 passed (pod limit 110), and both destroys plus the leftover
checks came back clean. Since then `1-cluster` has an IAM role for ExternalDNS and `2-platform` installs
ExternalDNS, for the `aws` overlay; that version is not tested yet. Its counts (58 and 15) are worked out
from the code, not yet seen in a plan.

Run every command block in this README in PowerShell from the repo root (the folder with the top-level
README.md), except blocks marked as k8s-control. The blocks never change folder, so you never need to `cd`
between them. Follow the steps in order.

## What it creates

Two Terraform folders. Apply them in order and destroy them in reverse.

| Folder | Creates |
|---|---|
| `1-cluster` | VPC with two public subnets and no NAT gateway; EKS 1.36 with one m7i-flex.large node (first zone only, to match its EBS volumes); add-ons (VPC CNI with prefix delegation and NetworkPolicy enforcement, kube-proxy, CoreDNS, Pod Identity agent, EBS CSI driver); IAM roles for the EBS CSI driver, the load balancer controller, External Secrets and ExternalDNS |
| `2-platform` | Gateway API CRDs v1.6.0 (downloaded from the release and checked against a SHA-256), AWS Load Balancer Controller v3.8.0 (default target type `ip`), External Secrets Operator v3.0.0, ExternalDNS v0.24.0 (chart 1.24.0) |

Why two folders: the Kubernetes provider has to reach the cluster while it plans, so it cannot plan in
the same run that creates the cluster. The load balancer controller also looks for the Gateway API CRDs
only when it starts, so `2-platform` installs them before the controller.

Security choices:

- From the internet the cluster API answers only `api_allowed_cidrs` (your IP). The node uses the
  private endpoint.
- The node's security group accepts nothing from the internet and there is no SSH key. Pods on the pod
  network cannot reach the node's instance metadata (IMDSv2, hop limit 1), so they cannot borrow the
  node's IAM role. Host-network system pods such as kube-proxy and the VPC CNI still can.
- Each controller's IAM role is tied to one service account through EKS Pod Identity. External Secrets
  can read the value of `syncright/app` and no other secret. ExternalDNS can change records in the
  `syncright.pokhrel.me` zone and no other, and only touches records it marked as its own with TXT
  records (named with the `extdns-` prefix), so the CAA and certificate validation records stay as they are.
- No customer-managed KMS key and no control plane logs (both bill). EKS still envelope-encrypts all
  Kubernetes API data with an AWS owned key.
- The load balancer accepts traffic from the whole internet on ports 80 and 443 (the controller's default).
  Restricting who can reach it is a later hardening step, and must not put your IP in this public repo.
- The VPC CNI enforces Kubernetes NetworkPolicies, so the app's default-deny rules apply here too. In the
  CNI's default mode a new pod is open for the few seconds until its policies attach.

## Before the first session (once)

1. The persistent stack is applied and the `syncright-tf` bridge profile exists
   ([persistent README](../persistent/README.md), step 2).
2. Your public IP, for `api_allowed_cidrs` (write it as `x.x.x.x/32`):
   ```powershell
   (Invoke-RestMethod https://checkip.amazonaws.com).Trim()
   ```
3. Create the two variable files (gitignored), then put your account ID in both and your IP in
   `terraform\aws\session\1-cluster\terraform.tfvars`:
   ```powershell
   Copy-Item terraform\aws\session\1-cluster\terraform.tfvars.example terraform\aws\session\1-cluster\terraform.tfvars
   Copy-Item terraform\aws\session\2-platform\terraform.tfvars.example terraform\aws\session\2-platform\terraform.tfvars
   ```
4. Check both folders. This downloads the providers and modules; it calls no AWS API and costs nothing:
   ```powershell
   terraform -chdir=terraform\aws\session\1-cluster init
   terraform -chdir=terraform\aws\session\1-cluster validate
   terraform -chdir=terraform\aws\session\2-platform init
   terraform -chdir=terraform\aws\session\2-platform validate
   ```
   Each folder's `.terraform.lock.hcl` pins the provider versions and is committed, as for the repo's
   other stacks. If `init` changes it (for example after raising a provider version), commit the change.
5. Before the first session that runs the app: type the app's 14 key/value pairs into the Secrets Manager
   secret `syncright/app` (console, Sydney region, Key/value tab), with exactly the key names the base
   uses. Copy the values from the laptop cluster, whose `MONGO_URI`, `MONGO_ROOT_PASSWORD`, `REDIS_URL`
   and `REDIS_PASSWORD` already point at the in-cluster `mongo` and `redis` Services (the `.env` of a PC
   run points at hosted databases instead). On k8s-control, this prints every key with its value, so copy
   them straight into the console and do not save or share the output:
   ```bash
   kubectl -n syncright get secret syncright-secrets -o go-template='{{range $k,$v := .data}}{{$k}}={{$v | base64decode}}{{"\n"}}{{end}}'
   ```
   Then check the key names (prints names only):
   ```powershell
   aws secretsmanager get-secret-value --secret-id syncright/app --query SecretString --output text --profile syncright --region ap-southeast-2 | ConvertFrom-Json | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
   ```
   The values stay in Secrets Manager across sessions. The Google OAuth client must list
   `https://syncright.pokhrel.me/api/auth/google/callback` as an authorized redirect URI.
   EKS gets no Docker Hub pull secret, so both app images must be public.

## Start a session

1. Sign in and check the account:
   ```powershell
   aws login --profile syncright --region ap-southeast-2
   aws sts get-caller-identity --profile syncright-tf --region ap-southeast-2
   ```
   The `Account` in the output must be the `account_id` in your `terraform.tfvars`.
2. If your public IP has changed (step 2 of "Before the first session"), update `api_allowed_cidrs` in
   `terraform\aws\session\1-cluster\terraform.tfvars`.
3. Create the cluster (about 15 minutes; billing starts here). Read the plan first: it must only add
   (58 to add expected), never change or destroy.
   ```powershell
   terraform -chdir=terraform\aws\session\1-cluster plan
   terraform -chdir=terraform\aws\session\1-cluster apply
   ```
4. Install the controllers (a few minutes). Expect "15 to add" (10 CRDs, 2 policy objects, 3 Helm
   releases).
   ```powershell
   terraform -chdir=terraform\aws\session\2-platform plan
   terraform -chdir=terraform\aws\session\2-platform apply
   ```
5. Check from Windows. Expect one `Ready` node, every pod `Running` (including
   `aws-load-balancer-controller`, `external-dns` and three `external-secrets` pods) and all three CRDs
   listed. The last command prints the node's pod limit. Expect 110; 29 would mean prefix delegation did
   not take effect. The kubeconfig context is named `syncright-eks`, and every kubectl command that talks
   to the cluster names it, so nothing runs against the laptop cluster by mistake. `update-kubeconfig` also
   makes `syncright-eks` the current context, so a bare `kubectl`, `helm` or `argocd` on Windows targets
   EKS until you switch back.
   ```powershell
   aws eks update-kubeconfig --name syncright --alias syncright-eks --region ap-southeast-2 --profile syncright
   kubectl --context syncright-eks get nodes
   kubectl --context syncright-eks get pods -A
   kubectl --context syncright-eks get crd gateways.gateway.networking.k8s.io loadbalancerconfigurations.gateway.k8s.aws clustersecretstores.external-secrets.io
   kubectl --context syncright-eks get nodes -o jsonpath="{.items[*].status.allocatable.pods}"
   ```
6. Deploy the app with the `aws` overlay (`apps/syncright/overlays/aws`). Until the laptop ArgoCD
   manages this cluster, apply it from Windows (needs step 5 of "Before the first session"). First do a
   server-side dry run, which checks the objects against the cluster's CRDs and admission webhooks
   without creating them. The namespace has to exist for that, so it is applied first:
   ```powershell
   kubectl --context syncright-eks apply -f apps/syncright/base/namespace.yaml
   kubectl --context syncright-eks apply -k apps/syncright/overlays/aws --dry-run=server
   ```
   If it reports no errors, apply for real:
   ```powershell
   kubectl --context syncright-eks apply -k apps/syncright/overlays/aws
   ```
7. Check the app. The secret is synced, Mongo's EBS volume is `Bound`, and every pod is `Running`. The
   Gateway shows the ALB's DNS name under `ADDRESS` and `PROGRAMMED` turns `True` after a few minutes.
   ```powershell
   kubectl --context syncright-eks get externalsecret,secret,pvc,pods -n syncright
   kubectl --context syncright-eks get gateway,httproute -n syncright
   ```
   ExternalDNS adds the DNS record about a minute later. Do not look the name up before the record exists:
   an early empty answer can stay cached for up to 15 minutes. First ask Route 53 until this prints
   `syncright.pokhrel.me.`:
   ```powershell
   aws route53 list-resource-record-sets --hosted-zone-id (aws route53 list-hosted-zones-by-name --dns-name syncright.pokhrel.me --query "HostedZones[0].Id" --output text --profile syncright --region ap-southeast-2) --query "ResourceRecordSets[?Type=='A'].Name" --output json --profile syncright --region ap-southeast-2
   ```
   Then, once this prints the ALB's addresses, open https://syncright.pokhrel.me:
   ```powershell
   Resolve-DnsName syncright.pokhrel.me -Type A
   ```

## End a session

1. If the app was deployed, first delete what the controllers created in AWS: the load balancer (made
   for the Gateway), its DNS record and the EBS volume (made for Mongo's PersistentVolumeClaim).
   Terraform does not track them, so they would keep billing (or, for the record, point at nothing)
   after the destroy. Delete the Gateway first, while the controllers still run: the command returns
   once the load balancer is gone. Then delete the GatewayClass: only the running load balancer
   controller can remove its finalizer, and left behind it makes the `2-platform` destroy hang and fail.
   Then delete the app's namespace, which removes Mongo and its volume claim, so the EBS volume is
   deleted too (the session's data goes with it, by design). The namespace delete also needs the
   controller running, to remove its finalizers on the load balancer and target group settings, so all
   of this step comes before the `2-platform` destroy:
   ```powershell
   kubectl --context syncright-eks delete gateway --all -n syncright
   kubectl --context syncright-eks delete gatewayclass aws-alb
   kubectl --context syncright-eks delete namespace syncright
   ```
   Wait until the first command prints `No resources found` (the volume is gone), and give ExternalDNS a
   minute to remove the A record and its ownership TXT (`extdns-a.syncright.pokhrel.me`); the second
   command, which lists both types, must then print `[]`:
   ```powershell
   kubectl --context syncright-eks get pv
   aws route53 list-resource-record-sets --hosted-zone-id (aws route53 list-hosted-zones-by-name --dns-name syncright.pokhrel.me --query "HostedZones[0].Id" --output text --profile syncright --region ap-southeast-2) --query "ResourceRecordSets[?Type=='A' || Type=='TXT'].Name" --output json --profile syncright --region ap-southeast-2
   ```
   Once ArgoCD manages the app (step 21 of the plan), it would recreate what you delete, so it has to
   let go of the app first; that step adds the command here.
2. Destroy in reverse order. First the controllers:
   ```powershell
   terraform -chdir=terraform\aws\session\2-platform destroy
   ```
   Go on only after it prints `Destroy complete!`. If it cannot reach the cluster because your IP
   changed, update `api_allowed_cidrs` and apply `1-cluster` first (see Notes). If the `2-platform`
   destroy fails for another reason (for example the Gateway API file cannot be downloaded), you can go on
   to step 3 as long as step 1 is done. `2-platform` creates nothing in AWS, and the next session's
   `2-platform` plan recreates what it had.
3. Then the cluster:
   ```powershell
   terraform -chdir=terraform\aws\session\1-cluster destroy
   ```
4. Remove the dead cluster's context from your kubeconfig (the next session adds it again):
   ```powershell
   kubectl config delete-context syncright-eks
   ```
   If you use another cluster from Windows, switch back to its context (the first command lists them):
   ```powershell
   kubectl config get-contexts
   kubectl config use-context NAME_FROM_THE_LIST
   ```
5. Check that nothing is left. Every command must print `[]`:
   ```powershell
   aws eks list-clusters --profile syncright --region ap-southeast-2 --output json --query clusters
   aws ec2 describe-instances --profile syncright --region ap-southeast-2 --output json --filters Name=instance-state-name,Values=pending,running,stopping,stopped --query "Reservations[].Instances[].InstanceId"
   aws elbv2 describe-load-balancers --profile syncright --region ap-southeast-2 --output json --query "LoadBalancers[].LoadBalancerName"
   aws ec2 describe-volumes --profile syncright --region ap-southeast-2 --output json --query "Volumes[].VolumeId"
   aws ec2 describe-addresses --profile syncright --region ap-southeast-2 --output json --query "Addresses[].PublicIp"
   aws ec2 describe-nat-gateways --profile syncright --region ap-southeast-2 --output json --filter Name=state,Values=pending,available --query "NatGateways[].NatGatewayId"
   aws ec2 describe-vpcs --profile syncright --region ap-southeast-2 --output json --filters Name=tag:Stack,Values=session --query "Vpcs[].VpcId"
   ```

## Notes

- **IP changed during a session:** update `api_allowed_cidrs` in
  `terraform\aws\session\1-cluster\terraform.tfvars`, then apply `1-cluster`:
  ```powershell
  terraform -chdir=terraform\aws\session\1-cluster apply
  ```
  Read the plan before answering yes. Normally only the cluster's public access list changes. If AWS has
  released a newer add-on version or node AMI since the session started, the plan also updates it. A new
  AMI replaces the only node, so the app restarts.
- **Newer Gateway API CRDs:**
  1. Get the checksum of the new release (set `$v` to it):
     ```powershell
     $v = "v1.6.0"
     $f = "$env:TEMP\gateway-api-standard-install.yaml"
     Invoke-WebRequest "https://github.com/kubernetes-sigs/gateway-api/releases/download/$v/standard-install.yaml" -OutFile $f
     (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
     ```
  2. Change the defaults of `gateway_api_version` and `gateway_api_sha256` together in
     `terraform\aws\session\2-platform\variables.tf`.
  3. Apply `2-platform`:
     ```powershell
     terraform -chdir=terraform\aws\session\2-platform apply
     ```
  4. Restart the controller so it sees any new kinds:
     ```powershell
     kubectl --context syncright-eks rollout restart deployment aws-load-balancer-controller -n kube-system
     ```
- **Kubernetes version:** every session builds a new cluster, so moving to a newer version is just a change
  to `kubernetes_version`. Check it first:
  ```powershell
  aws eks describe-cluster-versions --profile syncright --region ap-southeast-2
  ```
- **Lost state while the stack exists:** the EKS cluster, the node and its public IPv4 address keep
  billing. In the console, delete the EKS cluster (its node group first), then the `syncright` VPC.
  These are free but stay behind; delete them too:
  - IAM roles whose names start with `syncright-` (the cluster and the four controllers) or with
    `main-eks-node-group-` (the node);
  - customer-managed IAM policies whose names start with `AmazonEKS_` (made by the Pod Identity module);
  - an EC2 launch template whose name starts with `main-`.

  Then run the leftover checks above, plus this block, where every command must print `[]`:
  ```powershell
  aws iam list-roles --profile syncright --region ap-southeast-2 --output json --query "Roles[?starts_with(RoleName, 'syncright-') || starts_with(RoleName, 'main-eks-node-group-')].RoleName"
  aws iam list-policies --scope Local --profile syncright --region ap-southeast-2 --output json --query "Policies[?starts_with(PolicyName, 'AmazonEKS_')].PolicyName"
  aws ec2 describe-launch-templates --profile syncright --region ap-southeast-2 --output json --query "LaunchTemplates[?starts_with(LaunchTemplateName, 'main-')].LaunchTemplateName"
  ```
- **Not here yet:** a seed job (every session starts with an empty database), registering the cluster
  with the laptop ArgoCD, and a guard script that runs both folders and logs the hours.
