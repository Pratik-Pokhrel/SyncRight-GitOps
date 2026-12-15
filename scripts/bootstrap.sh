#!/usr/bin/env bash

# Owner: Pratik Pokhrel
# Date Created: 2026/12/13
# Last Date Modified: 2026/12/14
# Description: rebuilds the local cluster from wiped nodes: nodes (Ansible), storage,
#              Sealed Secrets key, platform (Terraform), ArgoCD app, smoke test.
#
# Run on k8s-control as your normal user (not root), from the repo root:
#   bash scripts/bootstrap.sh [worker-host-only-ip]
# Needs: ansible, terraform, kubectl, curl, python3 with PyYAML on k8s-control, SSH key access
#        to both nodes (Ansible connects to k8s-control over SSH too), and the Sealed Secrets key backup copied to $SEALED_KEY_FILE
#        (never kept in the repo).
# Safe to run again: every step converges. On a re-run the Sealed Secrets controller is
# restarted, and the Terraform applies ask for confirmation.

set -euo pipefail

WORKER_IP="${1:-192.168.56.11}"
SEALED_KEY_FILE="${SEALED_KEY_FILE:-$HOME/sealed-secrets-key-backup.yaml}"
# Version of the local-path storage provisioner (kubeadm ships no storage backend).
LOCAL_PATH_VERSION="${LOCAL_PATH_VERSION:-v0.0.30}"   # same version the cluster runs today
# kubectl and Terraform must look at the same cluster.
export KUBECONFIG="$HOME/.kube/config"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
START="$(date +%s)"
STEP=0

step() { STEP=$((STEP + 1)); printf '\n== Step %s: %s ==\n' "$STEP" "$1"; }
die()  { printf '\n[FAIL] %s\n' "$1" >&2; exit 1; }
ns_missing() {   # true only when the API says NotFound, not on any other kubectl error
  local out
  out="$(kubectl get namespace "$1" 2>&1 || true)"
  [[ "$out" == *NotFound* ]]
}

# --- Preflight: fail early, before anything is changed ---------------------------------
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root (kubectl and Ansible use your home folder)"
[[ "$WORKER_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "worker IP looks wrong: $WORKER_IP"
for tool in ansible-playbook terraform kubectl curl python3; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed on this node"
done
for f in ansible/site.yml ansible/inventory.ini ansible/group_vars/all.yml \
         terraform/local/main.tf terraform/local/versions.tf \
         platform/issuer.yaml platform/argocd-values.yaml platform/sealed-secrets-values.yaml \
         argocd/syncright-app.yaml scripts/smoke-test.sh; do
  [ -f "$ROOT/$f" ] || die "$f is missing from this copy of the repo (copy the whole folder from Windows first)"
done
if [ "${SKIP_KEY:-0}" = "1" ]; then
  echo "SKIP_KEY=1: the Sealed Secrets key will not be restored, so the app secrets will not decrypt"
  echo "and the wait for the app will time out."
else
  [ -f "$SEALED_KEY_FILE" ] || die "Sealed Secrets key backup not found at $SEALED_KEY_FILE"
  python3 -c 'import yaml' 2>/dev/null || die "python3 PyYAML is missing (sudo apt install python3-yaml)"
fi

step "Nodes: Ansible (swap, containerd, kubeadm init/join, Calico). Asks for the sudo password."
chmod 755 "$ROOT/ansible"   # Ansible ignores ansible.cfg in a world-writable folder
( cd "$ROOT/ansible" && ansible-playbook site.yml -K )

step "Wait for both nodes to be Ready"
# The worker's Node object can appear a few seconds after the join command returns.
for _ in $(seq 1 24); do
  [ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -eq 2 ] && break
  sleep 5
done
[ "$(kubectl get nodes --no-headers | wc -l)" -eq 2 ] || die "expected 2 nodes, see: kubectl get nodes"
kubectl wait --for=condition=Ready node --all --timeout=600s
kubectl get nodes -o wide

step "Storage: local-path provisioner (only when missing)"
if ns_missing local-path-storage; then
  kubectl apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/${LOCAL_PATH_VERSION}/deploy/local-path-storage.yaml"
  kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s
fi
kubectl patch storageclass local-path \
  -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

step "Sealed Secrets key: restore it BEFORE the controller exists, so a rebuild starts from your key"
if [ "${SKIP_KEY:-0}" = "1" ]; then
  echo "skipped (SKIP_KEY=1)"
else
  # The backup carries uid/resourceVersion, which makes a second apply fail with a Conflict.
  # Strip them on the fly (the secret never leaves the pipe) so the step can be repeated.
  python3 - "$SEALED_KEY_FILE" <<'PY' | kubectl apply -f -
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
items = doc["items"] if doc.get("kind") == "List" else [doc]
for item in items:
    for field in ("uid", "resourceVersion", "creationTimestamp", "managedFields"):
        item["metadata"].pop(field, None)
out = {"apiVersion": "v1", "kind": "List", "items": items}
print(yaml.safe_dump(out))
PY
  # On a re-run the controller already exists, so make it reload the keys.
  if kubectl -n kube-system get deployment sealed-secrets-controller >/dev/null 2>&1; then
    kubectl -n kube-system rollout restart deployment/sealed-secrets-controller
    kubectl -n kube-system rollout status deployment/sealed-secrets-controller --timeout=300s
  fi
fi

step "Platform: Terraform, phase 1 (the four Helm releases)"
cd "$ROOT/terraform/local"
terraform init -input=false
# A rebuilt cluster has none of the releases, so an old state would be wrong. Keep it aside,
# but only when all three release namespaces and the sealed-secrets controller are really gone.
if [ -f terraform.tfstate ] && ns_missing argocd && ns_missing ingress-nginx && ns_missing cert-manager \
   && ! kubectl -n kube-system get deployment sealed-secrets-controller >/dev/null 2>&1; then
  echo "Fresh cluster: moving the stale Terraform state aside."
  mv terraform.tfstate "terraform.tfstate.pre-rebuild.$(date +%Y%m%d%H%M%S)"
fi
# The ClusterIssuer needs the cert-manager CRDs, which do not exist yet, so apply the charts first.
terraform apply \
  -target=helm_release.sealed_secrets \
  -target=helm_release.ingress_nginx \
  -target=helm_release.cert_manager \
  -target=helm_release.argocd

step "Platform: Terraform, phase 2 (everything else, including the ClusterIssuer)"
terraform apply

step "Deploy the app: apply the ArgoCD Application"
kubectl apply -f "$ROOT/argocd/syncright-app.yaml"

step "Wait for ArgoCD to report Synced and Healthy (up to 15 minutes)"
state=""
for _ in $(seq 1 90); do
  state="$(kubectl get application syncright -n argocd \
    -o jsonpath='{.status.sync.status} {.status.health.status}' 2>/dev/null | xargs || true)"
  echo "  syncright: ${state:-not reported yet}"
  [ "$state" = "Synced Healthy" ] && break
  sleep 10
done
[ "$state" = "Synced Healthy" ] || die "the app did not become Synced and Healthy in time"

step "Smoke test"
# Use the host the ingress really answers on, fall back to the worker IP.
HOST="$(kubectl -n syncright get ingress -o jsonpath='{.items[0].spec.rules[0].host}' 2>/dev/null || true)"
HOST="${HOST:-syncright.${WORKER_IP}.nip.io}"
bash "$ROOT/scripts/smoke-test.sh" syncright "${HOST}:30443"

step "Sealed Secrets keys: is the backup complete?"
IN_CLUSTER="$(kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key --no-headers | wc -l)"
if [ "${SKIP_KEY:-0}" != "1" ]; then
  IN_BACKUP="$(python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); print(len(d["items"]) if d.get("kind") == "List" else 1)' "$SEALED_KEY_FILE")"
  if [ "$IN_CLUSTER" -gt "$IN_BACKUP" ]; then
    echo "[WARN] the cluster holds $IN_CLUSTER keys but the backup has $IN_BACKUP."
    echo "       Export the keys again and replace the off-repo backup before the next wipe."
  else
    echo " [OK] $IN_CLUSTER key(s) in the cluster, $IN_BACKUP in the backup"
  fi
fi

printf '\nBootstrap finished in %s seconds.\n' "$(( $(date +%s) - START ))"
