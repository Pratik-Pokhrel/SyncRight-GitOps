#!/usr/bin/env bash

# Owner: Pratik Pokhrel
# Date Created: 2026/12/18
# Last Date Modified: 2026/12/18
# Description: captures the cluster state at one moment into a timestamped file (read-only)
# Usage: ./scripts/incident-logger.sh <label>    e.g. ./scripts/incident-logger.sh kubelet-stop-before
# Output goes to ~/incidents/ on the machine you run it on, outside the repo, so evidence is
# never committed by accident. Override with INCIDENT_DIR=/some/dir.

set -uo pipefail

LABEL="${1:?Usage: ./incident-logger.sh <label>}"
NS="${NS:-syncright}"
DIR="${INCIDENT_DIR:-$HOME/incidents}"

# Keep the label safe for a file name.
SAFE="$(printf '%s' "$LABEL" | tr -c 'A-Za-z0-9._-' '_')"
umask 077   # the evidence holds pod and node names: owner-only
mkdir -p "$DIR"
OUT="$DIR/$(date +%Y%m%d-%H%M%S)-${SAFE}.txt"

run() {
  echo
  echo "### $*"
  # A failing command is part of the evidence (an API that is down is the point), so keep going.
  timeout 20 "$@" 2>&1 || echo "(exit code $?)"
}

{
  echo "label:  $LABEL"
  echo "time:   $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "host:   $(hostname)"
  run kubectl get nodes -o wide
  run kubectl get pods -n "$NS" -o wide
  run kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded
  run kubectl get application -n argocd
  run kubectl get events -n "$NS" --sort-by=.lastTimestamp
  run kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp
} | tee "$OUT"

echo
echo "Saved to $OUT"
