# AWS session stack

The EKS cluster that runs SyncRight on AWS. It is created at the start of a work session and destroyed at
the end, because it bills by the hour while it exists (about $0.23 an hour from the credits before the
`aws` overlay adds the load balancer: control plane $0.10, the m7i-flex.large node $0.1197 at the Sydney
price of 2026-12-24, its public IPv4 address $0.005, and a little for its disk). The load balancer adds a
few cents an hour. The plan's figure of about $0.24 already includes the load balancer but assumed a lower
node price. The zone, certificate and secret are in the [persistent stack](../persistent/README.md) and stay.

**Status (2026-12-29):** two sessions have run the app. On 2026-12-28 the `aws` overlay was applied with
kubectl: the ExternalSecret synced all 14 keys, Mongo's gp3 volume bound, the Gateway got its ALB,
ExternalDNS published `syncright.pokhrel.me`, and login, rooms and the whiteboard worked for two users. On
2026-12-29 the laptop ArgoCD deployed the same overlay through the `syncright-aws` Application (`Synced`
and `Healthy`), and its self-heal recreated a Deployment that was deleted by hand. Both teardowns, in the
order below, left nothing behind (`1-cluster` destroys 58 resources, `2-platform` 15). An earlier session
on 2026-12-27, before ExternalDNS, tested the cluster without the app. Since then `1-cluster` also makes the
load balancer's security group, so it now creates and destroys 59 resources (not run yet).

## What it creates

Two Terraform folders. Apply them in order and destroy them in reverse.

| Folder | Creates |
|---|---|
| `1-cluster` | VPC with two public subnets and no NAT gateway; EKS 1.36 with one m7i-flex.large node (first zone only, to match its EBS volumes); add-ons (VPC CNI with prefix delegation and NetworkPolicy enforcement, kube-proxy, CoreDNS, Pod Identity agent, EBS CSI driver); IAM roles for the EBS CSI driver, the load balancer controller, External Secrets and ExternalDNS; the load balancer's security group `syncright-alb` |
| `2-platform` | Gateway API CRDs v1.6.0 (downloaded from the release and checked against a SHA-256), AWS Load Balancer Controller v3.8.0 (default target type `ip`), External Secrets Operator v3.0.0, ExternalDNS v0.24.0 (chart 1.24.0) |

Why two folders: the Kubernetes provider has to reach the cluster while it plans, so it cannot plan in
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
changes every session. ArgoCD reaches the cluster's public API endpoint, so it needs the same
`api_allowed_cidrs` entry as the person running Terraform.

## Requirements

- The persistent stack is applied, and the AWS profile Terraform uses can read an `aws login` session
  (see the persistent README).
- `terraform.tfvars` in each folder (gitignored), made from `terraform.tfvars.example`: the account ID in
  both, and the caller's public IP as `/32` in `api_allowed_cidrs` (`1-cluster`).
- To run the app: the secret `syncright/app` holds the same 14 keys as the base's `syncright-secrets`,
  with the database keys pointing at the in-cluster `mongo` and `redis` Services, plus
  `SEED_ADMIN_USERNAME`, `SEED_ADMIN_EMAIL` and `SEED_ADMIN_PASSWORD` for the admin account (without
  them the seed Job logs that and creates nothing). The Google OAuth client
  lists `https://syncright.pokhrel.me/api/auth/google/callback` as a redirect URI. EKS gets no Docker Hub
  pull secret, so both app images must be public.

Each folder's `.terraform.lock.hcl` pins the provider versions and is committed, as for the repo's other
stacks.

## Security choices

- From the internet the cluster API answers only `api_allowed_cidrs`. The node uses the private endpoint.
- The node's security group accepts nothing from the internet and there is no SSH key. Pods on the pod
  network cannot reach the node's instance metadata (IMDSv2, hop limit 1), so they cannot borrow the
  node's IAM role. Host-network system pods such as kube-proxy and the VPC CNI still can.
- Each controller's IAM role is tied to one service account through EKS Pod Identity. External Secrets
  can read the value of `syncright/app` and no other secret. ExternalDNS can change records in the
  `syncright.pokhrel.me` zone and no other, and only touches records it marked as its own with TXT
  records (named with the `extdns-` prefix), so the CAA and certificate validation records stay as they are.
- No customer-managed KMS key and no control plane logs (both bill). EKS still envelope-encrypts all
  Kubernetes API data with an AWS owned key.
- Only the addresses in `site_allowed_cidrs` (or, if it is unset, `api_allowed_cidrs`) can reach the load
  balancer on ports 80 and 443. `1-cluster` puts them into the security group `syncright-alb`, and the
  overlay's LoadBalancerConfiguration names that group, so the addresses stay in the gitignored
  `terraform.tfvars` and no public IP is in this repo. The controller would otherwise open both ports to the whole
  internet. Written on 2026-12-29, not run yet.
- The VPC CNI enforces Kubernetes NetworkPolicies, so the app's default-deny rules apply here too, for
  incoming and outgoing traffic: each pod may connect only to DNS and what it needs (the backend to Mongo,
  Redis and HTTPS on public addresses; the seed Job to Mongo). In the CNI's default mode a new pod is open
  for the few seconds until its policies attach. The outgoing rules were written on 2026-12-29 and have
  not run on EKS yet.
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

Then `2-platform` is destroyed, then `1-cluster`. `2-platform` creates nothing in AWS, so if its destroy
fails after the steps above, destroying `1-cluster` still leaves nothing behind. The cluster is also
removed from ArgoCD, so the laptop ArgoCD does not keep trying to reach a cluster that no longer exists.

## Notes

- **API access list.** The cluster API is open only to `api_allowed_cidrs`. The same list also decides
  who can open the site, unless `site_allowed_cidrs` is set. If the caller's IP changes
  during a session, applying `1-cluster` again updates it. That plan can also pick up a newer add-on
  version or node AMI, and a new AMI replaces the only node, so the app restarts.
- **Gateway API CRDs.** `gateway_api_version` and `gateway_api_sha256` in `2-platform/variables.tf` change
  together. After an upgrade, the load balancer controller needs a restart to see any new kinds.
- **Kubernetes version.** Every session builds a new cluster, so a newer version is just a change to
  `kubernetes_version`.
- **Lost state.** If the state is lost while the stack exists, the cluster, node and public IPv4 address
  keep billing until deleted by hand. The free leftovers are the IAM roles starting with `syncright-` or
  `main-eks-node-group-`, customer-managed IAM policies starting with `AmazonEKS_` (made by the Pod
  Identity module), and an EC2 launch template starting with `main-`.
- **Guard script.** [`scripts/aws-guard.ps1`](../../../scripts/aws-guard.ps1) runs a whole session from
  Windows: `start` checks the account and the caller's IP, applies both folders, checks the cluster, deploys
  the app (through ArgoCD with `-ArgoCD`), waits for the load balancer and DNS record, then for the admin
  seed Job; `stop` runs the teardown order above, refuses to destroy while an EBS volume is still there,
  destroys both folders and runs the leftover checks; `check` runs only the leftover checks; `hours` totals
  the logged session hours (the log is gitignored). Terraform's own prompts are left to the person running
  it. Written on 2026-12-29, not run against AWS yet.
- **Admin seed:** every session starts with an empty database, so `seed-admin.yaml` in the overlay creates
  the admin account from the three `SEED_ADMIN_*` keys, using the backend image and the app's own user
  model. It is an ordinary Job. ArgoCD leaves it out of the app's health, so a failed seed never holds up
  the app, and deletes and recreates it on every full sync (an auto-sync after a new commit, or a manual
  sync), which is safe because the seed is idempotent; a self-heal sync re-applies only the objects that
  drifted, so it does not re-run the seed. It changes nothing if that email already belongs to an admin,
  fails if it belongs to any other user, and logs neither the email nor the password. The guard script's
  `start` waits for it and prints its last log lines. Written on 2026-12-29, not run on EKS yet.
