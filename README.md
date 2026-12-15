# SyncRight-GitOps

Kubernetes manifests and automation for deploying **Sync-Right**, a browser-based collaborative learning platform with real-time video, chat and a shared whiteboard. ArgoCD watches this repo and keeps the cluster in sync with it.

> Work in progress. The project is built in phases and this README is updated as each one is completed.

## Overview

- **App:** Sync-Right (React, Node/Express, MongoDB, Redis, Socket.io, WebRTC). The application code lives in a separate repo. This repo holds deployment config only.
- **Cluster:** Two Ubuntu VMs (control plane and worker) built with kubeadm, containerd and Calico, on a Host-Only network.
- **Ingress and TLS:** ingress-nginx (NodePort 30080/30443) and cert-manager with a self-signed issuer.
- **GitOps:** ArgoCD pulls from this repo and reconciles the cluster to match it, including drift correction.
- **Secrets:** Sealed Secrets. Only encrypted `SealedSecret` files are committed here, so the repo can stay public.

## Repo structure

```
SyncRight-GitOps/
├─ ansible/       Node configuration with Ansible
├─ apps/
│  └─ syncright/  Kustomize: base/ (shared manifests, sealed secrets) and overlays/local/ (watched by ArgoCD)
├─ argocd/        ArgoCD Application definitions
├─ platform/      Helm values and the cert issuer
├─ scripts/       preflight-check.sh, smoke-test.sh, bootstrap.sh
├─ terraform/     local/ platform layer (Helm releases); aws-proof/ throwaway EKS proof run (apply, check, destroy)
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
