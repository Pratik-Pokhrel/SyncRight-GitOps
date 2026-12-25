#!/usr/bin/env bash

# Owner: Pratik Pokhrel
# Date Created: 2026/12/25
# Description: proves a new Mongo creates the app's own user. Starts a throwaway copy of the live
#              Mongo pod (same image, settings, init script and secret keys) on an empty volume,
#              waits for its first start, logs in to the copy with the app's URI, then removes it.
#              Never touches the real Mongo or its data. Run on k8s-control once ArgoCD has synced
#              the init script (the mongo-init ConfigMap in 2-mongo.yaml).
# Usage: bash scripts/mongo-init-test.sh   (from the repo root on k8s-control)

set -euo pipefail

NS="${NS:-syncright}"
POD="mongo-init-test"

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || { echo "$tool not found" >&2; exit 1; }
done

cleanup() { kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# On a failure, show what the copy said before the EXIT trap removes it.
show_copy() {
  echo "--- last 40 log lines from the copy ---"
  kubectl logs "$POD" -n "$NS" --tail=40 2>/dev/null || true
  echo "--- the copy's container state ---"
  kubectl get pod "$POD" -n "$NS" -o jsonpath='{range .status.containerStatuses[*]}{.name}{": "}{.state}{"\n"}{end}' 2>/dev/null || true
  echo "--- events for the copy ---"
  kubectl get events -n "$NS" --field-selector "involvedObject.name=$POD" 2>/dev/null | tail -n 10 || true
}

kubectl delete pod "$POD" -n "$NS" --ignore-not-found >/dev/null

# The copy takes the StatefulSet's live pod template, so it runs exactly what a new Mongo would.
# Its own label keeps it out of the mongo Service, and its data volume is an empty emptyDir.
# shellcheck disable=SC2016  # $pod is a jq variable, not a shell one
kubectl get statefulset mongo -n "$NS" -o json \
  | jq --arg pod "$POD" '{
      apiVersion: "v1",
      kind: "Pod",
      metadata: { name: $pod, labels: { app: $pod } },
      spec: (.spec.template.spec + {
        restartPolicy: "Never",
        volumes: ((.spec.template.spec.volumes // []) + [{ name: "data", emptyDir: { sizeLimit: "1Gi" } }])
      })
    }' \
  | kubectl apply -n "$NS" -f - >/dev/null

echo "waiting for the copy to finish its first start (up to 3 minutes)"
DONE=""
PHASE=""
for _ in $(seq 1 36); do
  PHASE="$(kubectl get pod "$POD" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  case "$PHASE" in
    Failed|Succeeded) break ;;
  esac
  # Read the log into a variable first: grep -q at the end of a pipe can make the pipe fail.
  LOGS="$(kubectl logs "$POD" -n "$NS" 2>/dev/null || true)"
  if grep -q 'MongoDB init process complete' <<<"$LOGS"; then
    DONE=1
    break
  fi
  sleep 5
done

echo "--- init lines from the copy's log ---"
LOGS="$(kubectl logs "$POD" -n "$NS" 2>/dev/null || true)"
grep -E 'docker-entrypoint-initdb\.d|create-app-user|init process complete' <<<"$LOGS" || true

if [ -z "$DONE" ]; then
  show_copy
  echo "Mongo init test FAILED: the copy did not finish its first start (pod phase: ${PHASE:-unknown})."
  exit 1
fi

if ! grep -q 'create-app-user: created' <<<"$LOGS"; then
  show_copy
  echo "Mongo init test FAILED: the init script did not report creating a user."
  exit 1
fi

kubectl wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=120s >/dev/null \
  || { show_copy; echo "Mongo init test FAILED: the copy never became Ready."; exit 1; }

echo "--- logging in to the copy as the app ---"
# 127.0.0.1, not the host in the URI: "mongo" is the real Mongo and would prove nothing here.
# Exit code 2 means the login worked but the user or its role is wrong.
CHECK='
    const uri = (process.env.APP_MONGO_URI || "").replace(/@[^\/]+\//, "@127.0.0.1:27017/");
    const d = connect(uri);
    const a = d.runCommand({ connectionStatus: 1 }).authInfo;
    const users = a.authenticatedUsers;
    const roles = a.authenticatedUserRoles;
    printjson({ users: users, roles: roles });
    if (users.length !== 1 || users[0].user === process.env.MONGO_INITDB_ROOT_USERNAME) {
      print("not logged in as exactly one user other than root");
      quit(2);
    }
    if (roles.length !== 1 || roles[0].role !== "readWrite" || roles[0].db !== d.getName()) {
      print("the user does not have just readWrite on " + d.getName());
      quit(2);
    }'

# The pod can look Ready while the temporary init server is up, and the real mongod starts a moment
# after "init process complete", so the login is retried for up to a minute.
RESULT=1
for _ in $(seq 1 12); do
  if kubectl exec -n "$NS" "$POD" -- mongosh --quiet --nodb --eval "$CHECK"; then RESULT=0; break; else RESULT=$?; fi
  [ "$RESULT" -eq 1 ] || break
  sleep 5
done

if [ "$RESULT" -ne 0 ]; then
  show_copy
  echo "Mongo init test FAILED: could not log in to the new copy as the app user with readWrite on its database."
  exit 1
fi

echo "Mongo init test passed: a new Mongo creates the app's user by itself. The copy is removed on exit."
