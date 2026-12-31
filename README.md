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
- **AWS (in progress):** the app runs on EKS at `syncright.pokhrel.me` (sub-domain delegated to Route 53, certificate from ACM). The long-lived pieces from `terraform/aws/persistent` are live: the zone is delegated and the certificate is issued. The EKS session stack (`terraform/aws/session`) and the `aws` overlay (`apps/syncright/overlays/aws`) ran the app there in a first session on 2026-12-28. That session applied the overlay with kubectl; on 2026-12-29 the laptop ArgoCD deployed it through a second Application (`argocd/syncright-aws-app.yaml`), so one ArgoCD now manages both clusters. Since 2026-12-31 the EKS node runs in a private subnet with no public IP, reached only through a bastion, with outbound traffic through one NAT gateway.

## Architecture (AWS session)

![SyncRight on AWS: private-node session architecture](images/syncright-aws-architecture.png)

One VPC across two availability zones. Visitors reach the app through the internet gateway and the ALB, which only lets in the allowed addresses. The single EKS node sits in a private subnet with no public IP: its outbound traffic goes through one NAT gateway, and SSH reaches it only through the key-only bastion, with Session Manager as the fallback. The laptop ArgoCD deploys through the EKS API, which also answers only the allowed addresses. Route 53, ACM and Secrets Manager belong to the persistent stack; everything else is created and destroyed every session.

## Repo structure

```
SyncRight-GitOps/
├─ ansible/       Node configuration with Ansible
├─ apps/
│  └─ syncright/  Kustomize: base/ (shared manifests, sealed secrets), overlays/local/ (watched by ArgoCD)
│                 and overlays/aws/ (EKS: Gateway and ALB, External Secrets, EBS volume)
├─ argocd/        ArgoCD Application definitions
├─ images/        Architecture diagram used in this README
├─ platform/      Helm values and the cert issuer
├─ scripts/       bootstrap.sh, preflight-check.sh, smoke-test.sh, etcd-backup.sh, mongo-restore-test.sh, mongo-init-test.sh, incident-logger.sh,
│                 aws-guard.ps1 (runs an AWS session: start, stop, ip, leftover check, hours log)
├─ terraform/     local/ platform layer (Helm releases); aws-proof/ throwaway EKS proof run (already destroyed);
│                 aws/persistent/ Route 53 zone, ACM certificate and empty secret (cheap, long-lived);
│                 aws/session/ network (VPC, NAT gateway, bastion), EKS cluster and its controllers,
│                 created and destroyed every work session
├─ .gitignore
├─ .gitleaks.toml secret-scan config (allows sealed-secret ciphertext only)
├─ LICENSE
└─ README.md
```

## AWS proof run (terraform/aws-proof)

Throwaway EKS cluster that proved the account can run one. It billed while it existed and was destroyed after the check. Its `terraform.tfvars` (gitignored) takes a `/32` IP and the 12-digit `account_id`; Terraform refuses any other account.

## AWS persistent stack (terraform/aws/persistent)

Creates the sub-domain zone `syncright.pokhrel.me`, its ACM certificate (DNS validated), a CAA record and an empty Secrets Manager secret. Cost is well under $1 a month. Applied on 2026-12-24: the four `syncright` NS records are live at Namecheap and the certificate is `ISSUED`. The secret holds the 14 keys the base uses and can also hold three optional keys for the admin seed Job. The values are set outside Terraform, so they never reach the state file.

Design notes (delegation, certificate validation, state recovery, teardown order) are in [terraform/aws/persistent/README.md](terraform/aws/persistent/README.md).

## AWS session stack (terraform/aws/session)

The network, bastion and EKS cluster for a work session. They bill by the hour (about $0.34 an hour with the NAT gateway, the bastion and the load balancer), so they are destroyed at the end of every session. Three folders, applied in order and destroyed in reverse:

- `0-network`: VPC with two public subnets (load balancer, NAT gateway, bastion) and two private subnets (EKS control plane, node), one NAT gateway, and a t4g.micro bastion that is the only SSH way in (key only, from the allowed address only; Session Manager as the fallback).
- `1-cluster`: EKS 1.36 with one m7i-flex.large node in a private subnet (no public IP; SSH only from the bastion), the core add-ons (NetworkPolicies enforced) and the EBS CSI driver, the IAM roles for the controllers (EKS Pod Identity), and the load balancer's security group `syncright-alb`.
- `2-platform`: Gateway API CRDs (pinned release, SHA-256 checked), AWS Load Balancer Controller, External Secrets Operator and ExternalDNS.

Written on 2026-12-25. Tested on 2026-12-27, before ExternalDNS was added, in one session without the app: both folders applied (54 and 14 resources), every cluster check passed, and the destroy left nothing behind. On 2026-12-28 the version with ExternalDNS ran the app: `2-platform` created 15 resources, the app came up at `https://syncright.pokhrel.me`, and the destroy again left nothing behind. On 2026-12-30 the guard script ran a full session through the laptop ArgoCD: the load balancer carried `syncright-alb`, HTTP redirected to HTTPS, the admin seed ran, and the teardown left nothing behind. On 2026-12-31 the first session with `0-network` ran: the node had no public IP and went out through the NAT gateway, SSH reached it only through the bastion, Session Manager reached both, the outgoing rules passed, and the teardown left nothing behind. What it creates, its security choices and the teardown order are in [terraform/aws/session/README.md](terraform/aws/session/README.md).

## Status

Done: phases 1-5 on the local cluster, the same-origin app images and the CI pipeline, a passing smoke test, the AWS persistent stack (delegated zone, issued certificate). Pod hardening: Pod Security `baseline` is enforced on the namespace; Mongo, Redis, the backend and the dump job run as non-root with no Linux capabilities; no app pod gets a Kubernetes API token; the Redis password is off the command line. The backend logs in to Mongo as its own user, `syncright_app`, which can only read and write the `syncright` database; only Mongo itself, the dump job and the restore test still use root. On the existing volume that user was created by hand on 2026-12-25; a new Mongo volume creates it by itself from the same URI (an init script in `2-mongo.yaml`), which `scripts/mongo-init-test.sh` confirmed on a throwaway copy of the Mongo pod on 2026-12-25. The AWS session stack (VPC, EKS, load balancer controller, External Secrets) is written in `terraform/aws/session` and passed a test session on 2026-12-27. The `aws` overlay ran the app on EKS on 2026-12-28 (login, rooms and the whiteboard checked with two users): a Gateway that the load balancer controller turns into an ALB with the ACM certificate, ExternalDNS (added to the session stack) for the DNS record, an ExternalSecret that builds `syncright-secrets` from `syncright/app`, a gp3 EBS volume for Mongo, and no dump job (each session starts with an empty database). A Job in the overlay creates the admin account from three optional keys in Secrets Manager (written on 2026-12-29, ran on EKS on 2026-12-30). The laptop ArgoCD deployed the overlay to EKS on 2026-12-29 through the `syncright-aws` Application, including self-heal of a deleted Deployment. A guard script, `scripts/aws-guard.ps1`, runs a whole session and logs the hours; its first full run was on 2026-12-30. The private-node network (`0-network`: NAT gateway, bastion) passed its first session on 2026-12-31. Hardening written on 2026-12-29: outbound NetworkPolicies (each pod may connect only to DNS and what it needs), a non-root frontend (nginx on port 8080 with a read-only root filesystem, image built from the app repo), and a load balancer security group that lets in only the allowed addresses, which never enter Git. On 2026-12-30 the local cluster passed with it (frontend as uid 101, backend HTTPS allowed and plain HTTP blocked, frontend outbound blocked, smoke and restore tests), and the EKS session confirmed the load balancer's security group; the outbound rules passed on EKS on 2026-12-31.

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
