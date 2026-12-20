#!/usr/bin/env bash

# Owner: Pratik Pokhrel
# Date Created: 2026/12/20
# Description: proves the newest Mongo dump restores. Restores it into a scratch database called
#              "restoretest" (never into "syncright"), prints the document counts, drops the
#              scratch database and removes the helper pod. Run on k8s-control.

set -euo pipefail

NS="${NS:-syncright}"
POD="mongo-restore-test"

command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }

cleanup() { kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

kubectl delete pod "$POD" -n "$NS" --ignore-not-found >/dev/null 2>&1

# The pod carries the label app=mongo-dump, which the NetworkPolicy allows to reach Mongo.
# It mounts the same backup volume as the CronJob. The password is read from the existing secret.
kubectl apply -n "$NS" -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: mongo-restore-test
  labels:
    app: mongo-dump
spec:
  restartPolicy: Never
  imagePullSecrets:
    - name: dockerhub
  containers:
    - name: restore
      image: mongo:7.0
      command: ["/bin/bash", "-c"]
      args:
        - |
          set -euo pipefail
          umask 077
          # mongosh takes the password on its command line; this pod lives for seconds.
          MS=(mongosh --host mongo --username root --password "$MONGO_ROOT_PASSWORD" --authenticationDatabase admin --quiet)
          # Always remove the scratch database and the password file, on success, failure or SIGTERM.
          trap 'rm -f /tmp/mongo.yaml; "${MS[@]}" --eval "db.getSiblingDB(\"restoretest\").dropDatabase()" >/dev/null 2>&1 || true' EXIT
          trap 'exit 143' TERM
          F="$(ls -1t /backup/mongo-*.archive.gz | head -n 1)"
          echo "restoring $F into the scratch database restoretest"
          PW=${MONGO_ROOT_PASSWORD//\'/\'\'}
          printf "password: '%s'\n" "$PW" > /tmp/mongo.yaml
          # Start from an empty scratch database so a leftover from an earlier run cannot fake a pass.
          "${MS[@]}" --eval 'db.getSiblingDB("restoretest").dropDatabase()' >/dev/null
          # Run in the background and wait, so the TERM trap fires at once instead of after mongorestore ends.
          mongorestore --host mongo --username root --authenticationDatabase admin \
            --config /tmp/mongo.yaml --gzip --archive="$F" --drop \
            --nsInclude='syncright.*' --nsFrom='syncright.*' --nsTo='restoretest.*' &
          wait $!
          echo "--- document counts in restoretest ---"
          "${MS[@]}" --eval 'const d=db.getSiblingDB("restoretest"); const n=d.getCollectionNames(); if (n.length===0) { print("NOTHING WAS RESTORED"); quit(1) } n.forEach(c=>print(c+": "+d[c].countDocuments({})))'
          echo "RESTORE TEST OK (scratch database is dropped on exit)"
      env:
        - name: MONGO_ROOT_PASSWORD
          valueFrom:
            secretKeyRef:
              name: syncright-secrets
              key: MONGO_ROOT_PASSWORD
      resources:
        requests: { cpu: 50m, memory: 64Mi }
        limits: { cpu: 500m, memory: 256Mi }
      volumeMounts:
        - name: backup
          mountPath: /backup
  volumes:
    - name: backup
      persistentVolumeClaim:
        claimName: mongo-backup
EOF

echo "waiting for the restore pod (up to 3 minutes)"
for _ in $(seq 1 36); do
  PHASE="$(kubectl get pod "$POD" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  case "$PHASE" in
    Succeeded|Failed) break ;;
  esac
  sleep 5
done

kubectl logs "$POD" -n "$NS" || true
if [ "${PHASE:-}" = "Succeeded" ]; then
  echo "Mongo restore test passed."
else
  echo "Mongo restore test FAILED (pod phase: ${PHASE:-unknown})."
  echo "If the run was cut short, a scratch database 'restoretest' may remain. Running this script again drops it first."
  exit 1
fi
