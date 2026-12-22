#!/usr/bin/env bash
# Teardown for the QEMU functional suite: deletes the job-owned kcli cluster
# and networks even when the run failed during bootstrap. Usage: cleanup.sh
# [--keep-vm]
set -Eeuo pipefail
CLUSTER_NAME=${CLUSTER_NAME:-ovsci}
KEEP_VM=${KEEP_VM:-false}

if [[ ${1:-} == --keep-vm || $KEEP_VM == true ]]; then
  echo ":: cleanup: KEEP_VM set, leaving $CLUSTER_NAME running"
  exit 0
fi

echo ":: cleanup: removing cluster $CLUSTER_NAME"
for _ in 1 2 3; do
  out=$(sudo -n kcli delete cluster "$CLUSTER_NAME" -y 2>&1) && break
  echo "$out" | grep -qi 'not found' && break
  sleep 10
done || true
echo ":: cleanup: removing networks"
sudo -n kcli delete network "${CLUSTER_NAME}-wire" -y 2>/dev/null | grep -qi 'not found' || true
sudo -n kcli delete network "${CLUSTER_NAME}-mgmt" -y 2>/dev/null | grep -qi 'not found' || true
sudo -n kcli delete network "${CLUSTER_NAME}" -y 2>/dev/null || true
sudo -n virsh list --all 2>/dev/null | grep -q "$CLUSTER_NAME" \
  && { sudo -n virsh destroy "${CLUSTER_NAME}-ctlplane-0" 2>/dev/null || true; \
       sudo -n virsh undefine "${CLUSTER_NAME}-ctlplane-0" --nvram 2>/dev/null || \
       sudo -n virsh undefine "${CLUSTER_NAME}-ctlplane-0" 2>/dev/null || true; } || true
echo ":: cleanup: done"
