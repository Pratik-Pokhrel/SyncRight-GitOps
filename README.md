# SyncRight-GitOps

Kubernetes manifests and automation for deploying **Sync-Right**, a browser-based collaborative learning platform with real-time video, chat and a shared whiteboard. ArgoCD watches this repo and keeps the cluster in sync with it.

> Work in progress. The project is built in phases and this README is updated as each one is completed.

## Overview

- **App:** Sync-Right (React, Node/Express, MongoDB, Redis, Socket.io, WebRTC). The application code lives in a separate repo. This repo holds deployment config only.
- **Cluster:** Two Ubuntu VMs (control plane and worker) built with kubeadm, containerd and Calico, on a Host-Only network.
- **Ingress and TLS:** ingress-nginx (NodePort 30080/30443) and cert-manager with a self-signed issuer.
- **GitOps:** ArgoCD pulls from this repo and reconciles the cluster to match it, including drift correction.
- **Secrets:** Sealed Secrets. Only encrypted `SealedSecret` files are committed here, so the repo can stay public.
- **Images:** built by the app repo's CI and tagged with the short merge-commit SHA (`pratikpokhrel2/syncright-k8s-server`, `syncright-k8s-client`). Bump the tag in `apps/syncright/base/` to roll out.
- **AWS (in progress):** the app will run on EKS at `syncright.pokhrel.me` (sub-domain delegated to Route 53, certificate from ACM). The long-lived pieces from `terraform/aws/persistent` are live: the zone is delegated and the certificate is issued. The EKS session stack (`terraform/aws/session`) is written but not yet validated or applied.

## Repo structure

```
SyncRight-GitOps/
├─ ansible/       Node configuration with Ansible
├─ apps/
│  └─ syncright/  Kustomize: base/ (shared manifests, sealed secrets) and overlays/local/ (watched by ArgoCD)
├─ argocd/        ArgoCD Application definitions
├─ platform/      Helm values and the cert issuer
├─ scripts/       bootstrap.sh, preflight-check.sh, smoke-test.sh, etcd-backup.sh, mongo-restore-test.sh, mongo-init-test.sh, incident-logger.sh
├─ terraform/     local/ platform layer (Helm releases); aws-proof/ throwaway EKS proof run (already destroyed);
│                 aws/persistent/ Route 53 zone, ACM certificate and empty secret (cheap, long-lived);
│                 aws/session/ EKS cluster and its controllers, created and destroyed every work session
├─ .gitignore
├─ .gitleaks.toml secret-scan config (allows sealed-secret ciphertext only)
├─ LICENSE
└─ README.md
```

## AWS proof run (terraform/aws-proof)

Throwaway EKS cluster to prove the account can run one. It bills while it exists, so destroy it as soon as the check is done.

1. Copy `terraform.tfvars.example` to `terraform.tfvars` (gitignored) and set your own `/32` IP and the 12-digit `account_id`. Terraform refuses any other account.
2. From `terraform/aws-proof`: `terraform init`, `terraform plan`, read it, then `terraform apply`. Login-based AWS credentials expire in minutes, so refresh them right before every apply and destroy.
3. Delete any LoadBalancer Services first, then `terraform destroy`.
4. Confirm nothing is left in ap-southeast-2: no EKS cluster, running EC2 instance, NAT gateway, load balancer, EBS volume or Elastic IP.

## AWS persistent stack (terraform/aws/persistent)

Creates the sub-domain zone `syncright.pokhrel.me`, its ACM certificate (DNS validated), a CAA record and an empty Secrets Manager secret. Cost is well under $1 a month. Applied on 2026-12-24: the four `syncright` NS records are live at Namecheap and the certificate is `ISSUED`. The secret is still empty on purpose (its keys are decided with the `aws` overlay).

1. Sign in with a named profile (`aws login --profile syncright`) and check it with `aws sts get-caller-identity --profile syncright --region ap-southeast-2`. Never use the default profile. Terraform cannot read that sign-in directly, so it uses a bridge profile, `syncright-tf`, set up once (step 2 of the stack README).
2. Copy `terraform.tfvars.example` to `terraform.tfvars` (gitignored) and set `account_id` and `aws_profile = "syncright-tf"`.
3. `terraform init`, `terraform plan` (expect 5 to add), then `terraform apply`.
4. Add the four `syncright` NS records at the registrar, wait for the certificate to become `ISSUED`, and set the secret values by hand in the console.

Full steps, teardown order and state recovery are in [terraform/aws/persistent/README.md](terraform/aws/persistent/README.md).

## AWS session stack (terraform/aws/session)

The EKS cluster for a work session. It bills by the hour (about $0.23 an hour before the load balancer, a few cents more with it), so it is destroyed at the end of every session. Two folders, applied in order and destroyed in reverse:

- `1-cluster`: VPC with public subnets and no NAT gateway, EKS 1.36 with one m7i-flex.large node, the core add-ons (NetworkPolicies enforced) and the EBS CSI driver, and the IAM roles for the controllers (EKS Pod Identity).
- `2-platform`: Gateway API CRDs (pinned release, SHA-256 checked), AWS Load Balancer Controller and External Secrets Operator.

Written on 2026-12-25 and not yet validated or applied. Steps, checks and the leftover list are in [terraform/aws/session/README.md](terraform/aws/session/README.md).

## Status

Done: phases 1-5 on the local cluster, the same-origin app images and the CI pipeline, a passing smoke test, the AWS persistent stack (delegated zone, issued certificate). Pod hardening: Pod Security `baseline` is enforced on the namespace; Mongo, Redis, the backend and the dump job run as non-root with no Linux capabilities; no app pod gets a Kubernetes API token; the Redis password is off the command line. The backend logs in to Mongo as its own user, `syncright_app`, which can only read and write the `syncright` database; only Mongo itself, the dump job and the restore test still use root. On the existing volume that user was created by hand on 2026-12-25; a new Mongo volume creates it by itself from the same URI (an init script in `2-mongo.yaml`), which `scripts/mongo-init-test.sh` confirmed on a throwaway copy of the Mongo pod on 2026-12-25. The AWS session stack (VPC, EKS, load balancer controller, External Secrets) is written in `terraform/aws/session` but not yet validated or applied. Next: an `aws` overlay and a second ArgoCD Application. Still to do before the AWS overlay goes live: a non-root frontend image, limits on outbound traffic, and restricting who can reach the load balancer.

## Roadmap

| Phase | Focus |
|---|---|
| 1 | Two-node Kubernetes cluster bring-up | 
| 2 | Deploying Sync-Right as a multi-tier app | 
| 3 | GitOps with ArgoCD and Sealed Secrets |
| 4 | Ansible and Terraform automation | 
| 5 | NetworkPolicies, adversary testing, failure testing | 
| 6 | AWS EKS deployment |


## License

See [LICENSE](LICENSE).
