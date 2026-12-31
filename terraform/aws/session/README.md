# AWS session stack

The network, bastion and EKS cluster that run SyncRight on AWS. They are created at the start of a work
session and destroyed at the end, because they bill by the hour while they exist: about $0.34 an hour from
the credits with the load balancer. That is the control plane ($0.10), the m7i-flex.large node ($0.1197 at
the Sydney price of 2026-12-24), the NAT gateway (about $0.059, plus about $0.059 per GB through it) and its
Elastic IP (about $0.005), the t4g.micro bastion with its public IPv4 address and disk (about $0.017), the
load balancer (a few cents) and a little for the node's disk. The zone, certificate and secret are in the
[persistent stack](../persistent/README.md) and stay.

**Status (2026-12-31):** four sessions have run the app. On 2026-12-28 the `aws` overlay was applied with
kubectl: the ExternalSecret synced all 14 keys, Mongo's gp3 volume bound, the Gateway got its ALB,
ExternalDNS published `syncright.pokhrel.me`, and login, rooms and the whiteboard worked for two users. On
2026-12-29 the laptop ArgoCD deployed the same overlay through the `syncright-aws` Application (`Synced`
and `Healthy`), and its self-heal recreated a Deployment that was deleted by hand. Both teardowns, in the
order below, left nothing behind (`1-cluster` destroys 58 resources, `2-platform` 15). An earlier session
on 2026-12-27, before ExternalDNS, tested the cluster without the app. Then `1-cluster` also got the load
balancer's security group, and in the run on 2026-12-30 it created and destroyed 59 resources: the ALB
carried `syncright-alb`, HTTP redirected to HTTPS, the admin seed created the account, and the teardown left
nothing behind.

**Private node, first run on 2026-12-31:** the node moved to a private subnet with no public IP. A new
`0-network` folder makes the VPC, one NAT gateway for the node's outgoing traffic, and a small bastion
that is the only SSH way in. The session created and destroyed `0-network`'s 26 resources. The node had no
public IP and reached the internet through the NAT gateway's address; SSH worked to the bastion with its
key (passwords refused) and to the node through it; Session Manager reached both; the API accepted one
/32; `ip` with an unchanged address changed nothing. The app came up through the laptop ArgoCD, outgoing
rules allowed backend HTTPS and blocked plain HTTP and the frontend, the site timed out from another
network, and the teardown left nothing behind (2.01 hours).

## What it creates

Three Terraform folders. Apply them in order and destroy them in reverse.

| Folder | Creates |
|---|---|
| `0-network` | VPC with two public subnets (the ALB, the NAT gateway, the bastion) and two private /22 subnets (the EKS control plane's network interfaces, the node); one NAT gateway in the first zone that both private subnets route through; the bastion (t4g.micro, Amazon Linux 2023, standard CPU credits, IMDSv2 only, encrypted disk) with its security group and a Session Manager role; the key pairs for the bastion and the node (public keys only) |
| `1-cluster` | EKS 1.36 in `0-network`'s private subnets, with one m7i-flex.large node in the first zone's private subnet (no public IP; the zone matches its EBS volumes and the NAT gateway); add-ons (VPC CNI with prefix delegation and NetworkPolicy enforcement, kube-proxy, CoreDNS, Pod Identity agent, EBS CSI driver); IAM roles for the EBS CSI driver, the load balancer controller, External Secrets and ExternalDNS; the load balancer's security group `syncright-alb` |
| `2-platform` | Gateway API CRDs v1.6.0 (downloaded from the release and checked against a SHA-256), AWS Load Balancer Controller v3.8.0 (default target type `ip`), External Secrets Operator v3.0.0, ExternalDNS v0.24.0 (chart 1.24.0) |

Why `0-network` is separate: the node pulls its images through the NAT gateway, and a node that boots
before that route exists never joins the cluster. Applying the network first, and checking the NAT
gateway before the cluster is created, makes the order certain instead of a matter of timing. `1-cluster`
finds the VPC, the subnets, the bastion's security group and the node's key pair by name and tag, so its
plan stops before anything changes if `0-network` is missing.

Why `2-platform` is separate: the Kubernetes provider has to reach the cluster while it plans, so it cannot plan in
the same run that creates the cluster. The load balancer controller also looks for the Gateway API CRDs
only when it starts, so `2-platform` installs them before the controller.

The app runs on it through the [`aws` overlay](../../../apps/syncright/overlays/aws): a Gateway that the
load balancer controller turns into an internet-facing ALB with the ACM certificate, an ExternalSecret that
builds `syncright-secrets` from `syncright/app`, a gp3 EBS volume for Mongo, and a Job that creates the
app's admin account in the empty database. ExternalDNS points `syncright.pokhrel.me` at the ALB.

The laptop ArgoCD deploys the overlay with a second Application,
[`argocd/syncright-aws-app.yaml`](../../../argocd/syncright-aws-app.yaml), first used on 2026-12-29 (the
2026-12-28 session applied the overlay with kubectl). Each session the new cluster is registered with ArgoCD under the
fixed name `syncright-eks`, and the Application targets that name rather than the cluster's URL, which
changes every session. ArgoCD reaches the cluster's public API endpoint from the same IP as the person
running Terraform, so the allowed address covers both.

## Requirements

- The persistent stack is applied, and the AWS profile Terraform uses can read an `aws login` session
  (see the persistent README).
- `terraform.tfvars` in each folder (gitignored), made from `terraform.tfvars.example`: the account ID and
  profile. No IP goes there. The guard script detects the caller's public IP and passes it with `-var`;
  `access.tfvars` in this folder (gitignored, made from `access.tfvars.example`) is the fallback when
  detection fails, and the one place for extra addresses or `site_allowed_cidrs`. The guard gives it to
  `0-network` and `1-cluster`.
- Two ed25519 SSH keys made once on the PC: `ssh-keygen -t ed25519 -f $HOME\.ssh\syncright-bastion` and
  the same for `syncright-node`. Terraform reads only the `.pub` files, so no private key is in any state.
- For the Session Manager way in: the AWS Session Manager plugin on the PC. The identity Terraform uses
  also needs `ssm:GetParameter` (the bastion's image) and `iam:PassRole` (its instance profile).
- To run the app: the secret `syncright/app` holds the same 14 keys as the base's `syncright-secrets`,
  with the database keys pointing at the in-cluster `mongo` and `redis` Services, plus
  `SEED_ADMIN_USERNAME`, `SEED_ADMIN_EMAIL` and `SEED_ADMIN_PASSWORD` for the admin account (without
  them the seed Job logs that and creates nothing). The Google OAuth client
  lists `https://syncright.pokhrel.me/api/auth/google/callback` as a redirect URI. EKS gets no Docker Hub
  pull secret, so both app images must be public.

Each folder's `.terraform.lock.hcl` pins the provider versions and is committed, as for the repo's other
stacks.

## Security choices

- From the internet the cluster API answers only the allowed addresses (the detected IP plus
  `api_allowed_cidrs`). The node uses the private endpoint.
- The node has no public IP and sits in a private subnet: nothing on the internet can reach it, and it
  reaches the internet only through the NAT gateway. Its SSH port accepts the bastion's security group
  and nothing else. The key is set in the node group's launch template, not with `remote_access`, which
  opens port 22 to everyone when no source security group is given. Pods on the pod network cannot
  reach the node's instance metadata (IMDSv2, hop limit 1), so they cannot borrow the node's IAM role.
  Host-network system pods such as kube-proxy and the VPC CNI still can.
- The bastion answers SSH from the allowed addresses only, with a key, never a password (Amazon Linux
  refuses passwords and a config file makes it explicit). Its role carries only the AWS-managed
  `AmazonSSMManagedInstanceCore` policy: Session Manager, which also lets the instance read SSM parameters
  (this repo keeps its secrets in Secrets Manager). It is rebuilt every session from the latest Amazon Linux
  image, so it starts patched and nothing lingers on it. The guard writes a session SSH config outside the
  repo (`ssh -F <it> node` jumps through the bastion with each host's own key) and deletes it at `stop`; the
  node's private key never goes onto the bastion.
- Session Manager is the way in when the key or the IP fails: the bastion and the node both carry
  `AmazonSSMManagedInstanceCore`, so `aws ssm start-session` works with no key and no open port, and each
  session is logged in CloudTrail.
- Each controller's IAM role is tied to one service account through EKS Pod Identity. External Secrets
  can read the value of `syncright/app` and no other secret. ExternalDNS can change records in the
  `syncright.pokhrel.me` zone and no other, and only touches records it marked as its own with TXT
  records (named with the `extdns-` prefix), so the CAA and certificate validation records stay as they are.
- No customer-managed KMS key and no control plane logs (both bill). EKS still envelope-encrypts all
  Kubernetes API data with an AWS owned key.
- Only the addresses in `site_allowed_cidrs` (or, if it is unset, the API's list) can reach the load
  balancer on ports 80 and 443. `1-cluster` puts them into the security group `syncright-alb`, and the
  overlay's LoadBalancerConfiguration names that group, so the addresses come from the guard and the
  gitignored `access.tfvars`, and no public IP is in this repo. The controller would otherwise open both
  ports to the whole internet. First run on 2026-12-30.
- The VPC CNI enforces Kubernetes NetworkPolicies, so the app's default-deny rules apply here too, for
  incoming and outgoing traffic: each pod may connect only to DNS and what it needs (the backend to Mongo,
  Redis and HTTPS on public addresses; the seed Job to Mongo). In the CNI's default mode a new pod is open
  for the few seconds until its policies attach. The outgoing rules were written on 2026-12-29 and
  passed on EKS on 2026-12-31.
- The kubeconfig context is named `syncright-eks`, so commands can name the cluster explicitly and never
  reach the laptop cluster by mistake.
- Registering the cluster with ArgoCD creates an `argocd-manager` service account with cluster-admin
  rights in EKS and stores its token in the laptop ArgoCD. The token dies with the cluster at the end of
  the session.

## Teardown order

The controllers create AWS resources that Terraform does not track: the ALB (for the Gateway), its DNS
record (ExternalDNS) and the EBS volume (for Mongo's volume claim). Left behind, they keep billing, or in
the record's case point at nothing. So they are deleted through Kubernetes first, while the controllers
still run. ArgoCD lets go of the app first: the `syncright-aws` Application has no resources finalizer,
so deleting it without cascading stops the sync (and its self-heal, which would recreate what is deleted)
and leaves the deployed objects in place. Then, in this order:

1. The Gateway. Its finalizer makes the controller remove the ALB, its target groups and its own
   backend security group, and ExternalDNS then removes the A record and its `extdns-a` TXT record.
   `syncright-alb` belongs to Terraform and goes away with `1-cluster`.
2. The GatewayClass. Only the running controller can remove its finalizer. Left behind, it makes the
   `2-platform` destroy hang.
3. The `syncright` namespace. This removes Mongo and its claim, so the EBS volume is deleted too (each
   session starts with an empty database, by design). The controller also removes its finalizers on the
   load balancer and target group configuration objects.

Then `2-platform` is destroyed, then `1-cluster`, then `0-network`. `2-platform` creates nothing in AWS,
so if its destroy fails after the steps above, destroying `1-cluster` still leaves nothing behind.
`0-network` goes last, and the guard destroys it only once `1-cluster`'s state is empty: the cluster's
network interfaces sit in its subnets, and a node still running without the NAT gateway would lose its way
out. Always run the teardown through the guard rather than `terraform destroy` by hand. The cluster is also
removed from ArgoCD, so the laptop ArgoCD does not keep trying to reach a cluster that no longer exists.

## Notes

- **Allowed addresses.** The bastion, the cluster API and (unless `site_allowed_cidrs` is set) the site
  answer only the detected IP plus `api_allowed_cidrs`. If the caller's IP changes during a session,
  `.\scripts\aws-guard.ps1 ip` detects it again and re-applies `0-network` and `1-cluster`. The
  `1-cluster` plan can also pick up a newer add-on version or node AMI, and a new AMI replaces the only
  node, so the app restarts. `stop` checks the IP first, because the teardown needs the cluster API.
- **Gateway API CRDs.** `gateway_api_version` and `gateway_api_sha256` in `2-platform/variables.tf` change
  together. After an upgrade, the load balancer controller needs a restart to see any new kinds.
- **Kubernetes version.** Every session builds a new cluster, so a newer version is just a change to
  `kubernetes_version`.
- **Lost state.** If the state is lost while the stack exists, the cluster, node, NAT gateway with its
  Elastic IP, bastion and public IPv4 addresses keep billing until deleted by hand. The free leftovers are
  the IAM roles starting with `syncright-` or `main-eks-node-group-`, the bastion's instance profile,
  customer-managed IAM policies starting with `AmazonEKS_` (made by the Pod Identity module), an EC2
  launch template starting with `main-`, and the key pairs `syncright-bastion` and `syncright-node`.
- **Guard script.** [`scripts/aws-guard.ps1`](../../../scripts/aws-guard.ps1) runs a whole session from
  Windows: `start` checks the account and the SSH keys, detects the caller's IP (two lookups must agree),
  applies `0-network`, checks the NAT gateway and the private routes, applies the other two folders, checks
  the cluster, deploys the app (through ArgoCD with `-ArgoCD`), waits for the load balancer and DNS record,
  writes the session SSH config, then waits for the admin seed Job; `stop` checks the IP, runs the teardown
  order above, refuses to destroy while an EBS volume is still there, destroys the three folders and runs
  the leftover checks; `ip` updates the allowed addresses mid-session; `check` runs only the leftover
  checks; `hours` totals the logged session hours (the log is gitignored). Terraform's own prompts are left
  to the person running it. First full run on 2026-12-30 (before `0-network`).
- **Admin seed:** every session starts with an empty database, so `seed-admin.yaml` in the overlay creates
  the admin account from the three `SEED_ADMIN_*` keys, using the backend image and the app's own user
  model. It is an ordinary Job. ArgoCD leaves it out of the app's health, so a failed seed never holds up
  the app, and deletes and recreates it on every full sync (an auto-sync after a new commit, or a manual
  sync), which is safe because the seed is idempotent; a self-heal sync re-applies only the objects that
  drifted, so it does not re-run the seed. It changes nothing if that email already belongs to an admin,
  fails if it belongs to any other user, and logs neither the email nor the password. The guard script's
  `start` waits for it and prints its last log lines. Written on 2026-12-29; ran on EKS on 2026-12-30.
