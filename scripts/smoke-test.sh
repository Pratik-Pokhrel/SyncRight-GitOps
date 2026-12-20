#!/usr/bin/env bash

# Owner: Pratik Pokhrel
# Date Created: 2026/10/06
# Last Date Modified: 2026/12/20
# Description: checks the Sync-Right stack is actually healthy


set -euo pipefail

if [ "$#" -eq 1 ]; then
  NS="syncright"
  HOST="$1"
else
  NS="${1:-syncright}"
  HOST="${2:?Usage: ./smoke-test.sh [namespace] <ingress-host[:port]>}"
fi
FAIL=0

echo "== Pods in $NS =="
# A pod counts as healthy only when it is Running AND every container is Ready (1/1, 2/2).
# Pods created by Jobs (the nightly Mongo dump, with its retries) are ignored: a Job reports its own
# result, and a failed first attempt followed by a successful retry is not an outage.
# Zero pods is a failure, not a pass.
PODS="$(kubectl get pods -n "$NS" -l '!job-name' --no-headers 2>/dev/null | awk '$3 != "Completed"')" || PODS=""
BAD="$(echo "$PODS" | awk 'NF { split($2, r, "/"); if ($3 != "Running" || r[1] != r[2]) print $1 }')"
if [ -z "$PODS" ]; then
  echo " [FAIL] no pods found in $NS"; FAIL=1
elif [ -z "$BAD" ]; then
  echo " [OK] all pods Running and Ready"
else
  echo " [FAIL] not Running or not Ready: $(echo "$BAD" | tr '\n' ' ')"; kubectl get pods -n "$NS"; FAIL=1
fi

echo "== Latest Mongo dump job =="
# Job pods are excluded above, so check the newest dump Job's own result here.
# No dump Job yet (fresh cluster) is not a failure; a Job with a Failed condition is.
if ! JOBS="$(kubectl get jobs -n "$NS" --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.conditions[?(@.type=="Failed")].status}{"\n"}{end}' 2>&1)"; then
  JOBS_ERR=1
else
  JOBS_ERR=0
fi
LAST="$(grep '^mongo-dump' <<<"$JOBS" | tail -n 1 || true)"
if [ "$JOBS_ERR" -eq 1 ]; then
  echo " [FAIL] could not list jobs: $JOBS"; FAIL=1
elif [ -z "$LAST" ]; then
  echo " [OK] no dump job has run yet"
elif [ "${LAST#*|}" = "True" ]; then
  echo " [FAIL] the newest dump job failed: ${LAST%%|*}"; FAIL=1
else
  echo " [OK] the newest dump job has not failed (${LAST%%|*})"
fi

echo "== Backend health via ingress =="
# Capture the body first: "curl | grep -q" can report a false failure under pipefail.
HEALTH="$(curl -sk --max-time 5 "https://${HOST}/api/health" || true)"
if grep -q '"success":true' <<<"$HEALTH"; then
  echo " [OK] backend healthy"
else
  echo " [FAIL] backend health check failed"; FAIL=1
fi

echo "== Socket.io via ingress =="
# The Engine.IO handshake answers with a JSON body containing "sid". If the ingress has no
# /socket.io rule, the frontend answers with index.html instead and this check fails.
HANDSHAKE="$(curl -sk --max-time 5 "https://${HOST}/socket.io/?EIO=4&transport=polling" || true)"
if grep -q '"sid"' <<<"$HANDSHAKE"; then
  echo " [OK] socket.io handshake reaches the backend"
else
  echo " [FAIL] socket.io handshake failed (chat, calls and whiteboard will not work)"; FAIL=1
fi

tcp() {
  kubectl exec -n "$NS" deploy/backend -- node -e \
    "require('net').connect($2,'$1').on('connect',()=>process.exit(0)).on('error',()=>process.exit(1))" &>/dev/null
}
echo "== Backend to datastores =="
if tcp mongo 27017; then echo " [OK] MongoDB reachable"; else echo " [FAIL] MongoDB unreachable"; FAIL=1; fi
if tcp redis 6379; then echo " [OK] Redis reachable"; else echo " [FAIL] Redis unreachable"; FAIL=1; fi

echo
[ "$FAIL" -eq 0 ] && echo "Smoke test passed." || { echo "Smoke test failed, see above."; exit 1; }
