# AWS session stack

The EKS cluster that runs SyncRight on AWS. It is created at the start of a work session and destroyed at
the end, because it bills by the hour while it exists (about $0.23 an hour from the credits before the
`aws` overlay adds the load balancer: control plane $0.10, the m7i-flex.large node $0.1197 at the Sydney
price of 2026-12-24, its public IPv4 address $0.005, and a little for its disk). The load balancer adds a
few cents an hour. The plan's figure of about $0.24 already includes the load balancer but assumed a lower
node price. The zone, certificate and secret are in the persistent stack and stay.

**Status (2026-12-25):** written, but never initialised, validated or applied. The expected counts and times
below are predictions until the first session confirms them.

Run every command block in this README in PowerShell from the repo root (the folder with the top-level
README.md). The blocks never change folder, so you never need to `cd` between them. Follow the steps in
order.

## What it creates

Two Terraform folders. Apply them in order and destroy them in reverse.

| Folder | Creates |
|---|---|
| `1-cluster` | VPC with two public subnets and no NAT gateway; EKS 1.36 with one m7i-flex.large node (first zone only, to match its EBS volumes); add-ons (VPC CNI with prefix delegation and NetworkPolicy enforcement, kube-proxy, CoreDNS, Pod Identity agent, EBS CSI driver); IAM roles for the EBS CSI driver, the load balancer controller and External Secrets |
| `2-platform` | Gateway API CRDs v1.6.0 (downloaded from the release and checked against a SHA-256), AWS Load Balancer Controller v3.8.0, External Secrets Operator v3.0.0 |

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
  can read the value of `syncright/app` and no other secret.
- No customer-managed KMS key and no control plane logs (both bill). EKS still envelope-encrypts all
  Kubernetes API data with an AWS owned key.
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
   `terraform init` also writes a `.terraform.lock.hcl` in each folder. Commit both with this stack, as
   the repo does for its other stacks, so later runs use the same provider versions.

## Start a session

1. Sign in and check the account:
   ```powershell
   aws login --profile syncright --region ap-southeast-2
   aws sts get-caller-identity --profile syncright-tf --region ap-southeast-2
   ```
   The `Account` in the output must be the `account_id` in your `terraform.tfvars`.
2. If your public IP has changed (step 2 of "Before the first session"), update `api_allowed_cidrs` in
   `terraform\aws\session\1-cluster\terraform.tfvars`.
3. Create the cluster (about 15 minutes; billing starts here). Read the plan first: it must only add,
   never change or destroy.
   ```powershell
   terraform -chdir=terraform\aws\session\1-cluster plan
   terraform -chdir=terraform\aws\session\1-cluster apply
   ```
4. Install the controllers (a few minutes). Expect "14 to add" (10 CRDs, 2 policy objects, 2 Helm
   releases).
   ```powershell
   terraform -chdir=terraform\aws\session\2-platform plan
   terraform -chdir=terraform\aws\session\2-platform apply
   ```
5. Check from Windows. Expect one `Ready` node, every pod `Running` (including
   `aws-load-balancer-controller` and three `external-secrets` pods) and all three CRDs listed. The last
   command prints the node's pod limit. Expect 110; 29 would mean prefix delegation did not take effect.
   The kubeconfig context is named `syncright-eks`, and every kubectl command that talks to the cluster
   names it, so nothing runs against the laptop cluster by mistake. `update-kubeconfig` also makes
   `syncright-eks` the current context, so a bare `kubectl`, `helm` or `argocd` on Windows targets EKS
   until you switch back.
   ```powershell
   aws eks update-kubeconfig --name syncright --alias syncright-eks --region ap-southeast-2 --profile syncright
   kubectl --context syncright-eks get nodes
   kubectl --context syncright-eks get pods -A
   kubectl --context syncright-eks get crd gateways.gateway.networking.k8s.io loadbalancerconfigurations.gateway.k8s.aws clustersecretstores.external-secrets.io
   kubectl --context syncright-eks get nodes -o jsonpath="{.items[*].status.allocatable.pods}"
   ```

## End a session

1. Once the `aws` overlay exists, first delete what the controllers created in AWS, meaning the load
   balancer (made for the Gateway) and the EBS volumes (made for the app's PersistentVolumeClaims).
   Terraform does not track them, so they would keep billing after the destroy. The overlay will add the
   exact commands here. Until then there is nothing to delete.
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
  - IAM roles whose names start with `syncright-` (the cluster and the three controllers) or with
    `main-eks-node-group-` (the node);
  - customer-managed IAM policies whose names start with `AmazonEKS_` (made by the Pod Identity module);
  - an EC2 launch template whose name starts with `main-`.

  Then run the leftover checks above, plus this block, where every command must print `[]`:
  ```powershell
  aws iam list-roles --profile syncright --region ap-southeast-2 --output json --query "Roles[?starts_with(RoleName, 'syncright-') || starts_with(RoleName, 'main-eks-node-group-')].RoleName"
  aws iam list-policies --scope Local --profile syncright --region ap-southeast-2 --output json --query "Policies[?starts_with(PolicyName, 'AmazonEKS_')].PolicyName"
  aws ec2 describe-launch-templates --profile syncright --region ap-southeast-2 --output json --query "LaunchTemplates[?starts_with(LaunchTemplateName, 'main-')].LaunchTemplateName"
  ```
- **Not here yet:** the GatewayClass, Gateway, EBS StorageClass, ExternalSecrets and seed job come with
  the `aws` overlay. The base NetworkPolicies let only ingress-nginx reach the web pods, so the `aws`
  overlay must allow the load balancer instead. The DNS record for syncright.pokhrel.me has no owner yet.
  Either Terraform in this stack creates it (the persistent stack's `zone_id` output is there for that),
  or ExternalDNS does, which would add its IAM role and install to this stack. It is decided together with
  the `aws` overlay. A guard script that runs both folders and logs the hours is planned.
