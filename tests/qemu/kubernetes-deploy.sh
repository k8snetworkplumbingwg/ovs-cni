#!/usr/bin/env bash
# Runner-side Kubernetes provisioning for the OVS-CNI QEMU suite: deploys the
# pinned Multus over the cluster bootstrap's copy, renders the stock SR-IOV
# device plugin ConfigMap from the real guest device facts, and waits for the
# exact allocatable resources. Runs on the GitHub runner with the kcli
# kubeconfig. Production components are untouched: pinned images, vendored
# manifests and fixture-only overlays.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
ROOT=$PWD
OVSCI_TESTS="$ROOT/tests/qemu"
CLUSTER_NAME=${CLUSTER_NAME:-ovsci}
VM="${CLUSTER_NAME}-ctlplane-0"
NODE="$VM.${CLUSTER_NAME}.lab"
KUBECONFIG=${KUBECONFIG:-/tmp/ovsci-stage/kubeconfig}
export KUBECONFIG

log() { echo ":: $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

log "Fetching guest device facts"
sudo -n kcli ssh "$VM" cat /opt/ovsci/device-facts.json > /tmp/ovsci-facts.json
jq -e .vf /tmp/ovsci-facts.json >/dev/null || die "device facts missing"
VF_KERNEL=$(jq -r '[.vfs[] | select(.role=="kernel") | .pci] | join(",")' /tmp/ovsci-facts.json)
VF_VFIO=$(jq -r '[.vfs[] | select(.role=="vfio") | .pci] | join(",")' /tmp/ovsci-facts.json)
VF_VDPA=$(jq -r '[.vfs[] | select(.role=="vdpa") | .pci] | join(",")' /tmp/ovsci-facts.json)
VDPA_CHARDEV=$(jq -r .vdpa.chardev /tmp/ovsci-facts.json)
[[ -n $VF_KERNEL && -n $VF_VFIO && -n $VF_VDPA ]] || die "missing VF roles"
log "kernel=[$VF_KERNEL] vfio=[$VF_VFIO] vdpa=[$VF_VDPA] $VDPA_CHARDEV"

log "Deploying pinned Multus v4.3.2 (thick)"
kubectl apply -f /tmp/ovsci-stage/multus-thick.yml > /dev/null
kubectl -n kube-system rollout status daemonset/kube-multus-ds --timeout=420s \
  || die "multus rollout failed"
MULTUS_IMAGE=$(kubectl -n kube-system get ds kube-multus-ds -o jsonpath='{.spec.template.spec.containers[0].image}')
echo "multus image: $MULTUS_IMAGE"

log "Rendering the device plugin ConfigMap"
readarray -t kern_bdfs < <(tr ',' '\n' <<<"$VF_KERNEL")
readarray -t vfio_bdfs < <(tr ',' '\n' <<<"$VF_VFIO")
readarray -t vdpa_bdfs < <(tr ',' '\n' <<<"$VF_VDPA")
jq -n \
  --argjson kern "$(printf '%s\n' "${kern_bdfs[@]}" | jq -R . | jq -s .)" \
  --argjson vfio "$(printf '%s\n' "${vfio_bdfs[@]}" | jq -R . | jq -s .)" \
  --argjson vdpa "$(printf '%s\n' "${vdpa_bdfs[@]}" | jq -R . | jq -s .)" \
  '{
    resourceList: [
      {resourceName: "vf-kernel", deviceType: "netDevice",
       selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["mock_smartnic_vf"], pciAddresses: $kern}},
      {resourceName: "vf-vfio", deviceType: "netDevice",
       selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["vfio-pci"], pciAddresses: $vfio}},
      {resourceName: "vf-vdpa", deviceType: "netDevice", vdpaType: "vhost",
       selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["mock_smartnic_vf"], pciAddresses: $vdpa}}
    ]
  }' > /tmp/sriovdp-config.json
kubectl -n kube-system create configmap sriovdp-config \
  --from-file=config.json=/tmp/sriovdp-config.json --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system delete pod -l app=sriovdp --ignore-not-found=true || true
kubectl apply -f "$OVSCI_TESTS/testdata/sriovdp-daemonset-v3.11.0.yaml"
kubectl -n kube-system rollout status daemonset/kube-sriov-device-plugin --timeout=300s \
  || die "device plugin rollout failed"

log "Waiting for the exact allocatable resources"
for i in $(seq 1 60); do
  out=$(kubectl get node "$NODE" -o json | jq -r '.status.allocatable | "k=\(.["ovsci.io/vf-kernel"] // "0") f=\(.["ovsci.io/vf-vfio"] // "0") v=\(.["ovsci.io/vf-vdpa"] // "0")"')
  read -r k f v <<<"$out"
  if [[ ${k:-0} == "${#kern_bdfs[@]}" && ${f:-0} == "${#vfio_bdfs[@]}" && ${v:-0} == "${#vdpa_bdfs[@]}" ]]; then
    log "allocatable: $out"
    break
  fi
  sleep 5
  [[ $i -lt 60 ]] || { kubectl -n kube-system logs daemonset/kube-sriov-device-plugin --tail=50; die "allocatable resources never appeared: $out"; }
done

log "Pre-pulling the test pod image"
sudo -n kcli ssh "$VM" 'sudo crictl pull registry.access.redhat.com/ubi9/ubi >/dev/null 2>&1 || echo pull-failed' || true
log "Kubernetes provisioning complete"
