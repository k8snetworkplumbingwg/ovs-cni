#!/usr/bin/env bash
# Runner-side Kubernetes provisioning for the OVS-CNI QEMU suite: deploys the
# pinned Multus over the cluster bootstrap's copy, renders the stock SR-IOV
# device plugin ConfigMap from the real guest device facts, and waits for the
# exact allocatable resources. Runs on the GitHub runner with the kcli
# kubeconfig. Production components are untouched: pinned images, vendored
# manifests and fixture-only overlays. Only pools for the selected modes are
# rendered; the vfio pool requires the vfio lane's earlier rebind to have run.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
ROOT=$PWD
OVSCI_TESTS="$ROOT/tests/qemu"
CLUSTER_NAME=${CLUSTER_NAME:-ovsci}
VM="${CLUSTER_NAME}-ctlplane-0"
NODE="$VM.${CLUSTER_NAME}.lab"
KUBECONFIG=${KUBECONFIG:-/tmp/ovsci-stage/kubeconfig}
export KUBECONFIG
: "${MODES:=veth,kernel-vf,vfio,vdpa}"
: "${MULTUS_VERSION:=v4.3.2}"

mode_on() { [[ ",$MODES," == *",$1,"* ]]; }

log() { echo ":: $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

log "Fetching guest device facts"
printf '%s\n' 'cat /opt/ovsci/device-facts.json' | sudo -n kcli ssh "$VM" "sudo bash -s" \
  > /tmp/ovsci-facts.json || die "cannot read device facts"
jq -e '.vfs | length' /tmp/ovsci-facts.json >/dev/null || die "device facts missing"
log "Deploying pinned Multus ${MULTUS_VERSION} (thick)"
# The tagged manifest still references the floating snapshot-thick image;
# pin it to the release tag like the kind lane does (cluster/up.sh).
sed "s/:snapshot-thick/:${MULTUS_VERSION}-thick/g" /tmp/ovsci-stage/multus-thick.yml \
  | kubectl apply -f - > /dev/null
kubectl -n kube-system rollout status daemonset/kube-multus-ds --timeout=420s \
  || die "multus rollout failed"
MULTUS_IMAGE=$(kubectl -n kube-system get ds kube-multus-ds -o jsonpath='{.spec.template.spec.containers[0].image}')
echo "multus image: $MULTUS_IMAGE"

# The Ginkgo suite (tests/kubernetes) also runs the candidate marker: deploy
# it as a fixture DaemonSet that runs the staged binary directly. The stock
# ovs-cni.yml DaemonSet would overwrite the CI-only shim in /opt/cni/bin
# with its initContainer copy.
log "Deploying the fixture marker DaemonSet (candidate marker binary)"
kubectl apply -f "$OVSCI_TESTS/testdata/marker-daemonset.yaml"
kubectl -n kube-system rollout status daemonset/ovs-cni-marker-fixture --timeout=300s \
  || die "marker rollout failed"

# Both test pod images: the QEMU lanes run UBI9 pods, the generic Ginkgo
# tests run the alpine pods used by the kind lane before.
log "Pre-pulling the test pod images"
printf '%s\n' 'crictl pull registry.access.redhat.com/ubi9/ubi >/dev/null 2>&1 || echo pull-failed
crictl pull quay.io/jitesoft/alpine >/dev/null 2>&1 || echo pull-failed' \
  | sudo -n kcli ssh "$VM" "sudo bash -s" || true

# One resource pool per selected mode, rendered from the live facts. In the
# stock v3.11.0 config schema vdpaType is a selector field.
pools="[]"
mode_on kernel-vf && pools=$(jq -cn --argjson p "$pools" --argjson kern "$(jq -c '[.vfs[] | select(.role=="kernel") | .pci]' /tmp/ovsci-facts.json)" \
  '$p + [{resourceName: "vf-kernel", deviceType: "netDevice", selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["mock_smartnic_vf"], pciAddresses: $kern}}]')
mode_on vfio && pools=$(jq -cn --argjson p "$pools" --argjson vfio "$(jq -c '[.vfs[] | select(.role=="vfio") | .pci]' /tmp/ovsci-facts.json)" \
  '$p + [{resourceName: "vf-vfio", deviceType: "netDevice", selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["vfio-pci"], pciAddresses: $vfio}}]')
mode_on vdpa && pools=$(jq -cn --argjson p "$pools" --argjson vdpa "$(jq -c '[.vfs[] | select(.role=="vdpa") | .pci]' /tmp/ovsci-facts.json)" \
  '$p + [{resourceName: "vf-vdpa", deviceType: "netDevice", selectors: {vendors: ["8086"], devices: ["10ca"], drivers: ["mock_smartnic_vf"], pciAddresses: $vdpa, vdpaType: "vhost"}}]')

if [[ $(jq 'length' <<<"$pools") == 0 ]]; then
  log "No device pools required for MODES=$MODES; skipping the device plugin"
  exit 0
fi
jq -n --argjson pools "$pools" '{resourceList: $pools}' > /tmp/sriovdp-config.json
log "Rendered $(jq -c '.resourceList | map(.resourceName)' /tmp/sriovdp-config.json) pools"

kubectl -n kube-system create configmap sriovdp-config \
  --from-file=config.json=/tmp/sriovdp-config.json --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system delete pod -l app=sriovdp --ignore-not-found=true || true
# The vhost-vdpa char device path is fixture-fact dependent; template it
# into the vendored DaemonSet before applying. CharDevice matches the node
# type; the fixture always publishes it (guest-devices.sh hard-fails without
# it), so no Or-create variant is needed.
VDPA_CHARDEV=$(jq -r .vdpa.chardev /tmp/ovsci-facts.json)
sed "s#__VDPA_CHARDEV__#${VDPA_CHARDEV}#" "$OVSCI_TESTS/testdata/sriovdp-daemonset-v3.11.0.yaml" \
  > /tmp/sriovdp-daemonset.yaml
kubectl apply -f /tmp/sriovdp-daemonset.yaml
kubectl -n kube-system rollout status daemonset/kube-sriov-device-plugin --timeout=300s \
  || die "device plugin rollout failed"

log "Waiting for the exact allocatable resources"
declare -A want=()
mode_on kernel-vf && want[vf-kernel]=$(jq -r '[.vfs[] | select(.role=="kernel")] | length' /tmp/ovsci-facts.json)
mode_on vfio && want[vf-vfio]=$(jq -r '[.vfs[] | select(.role=="vfio")] | length' /tmp/ovsci-facts.json)
mode_on vdpa && want[vf-vdpa]=$(jq -r '[.vfs[] | select(.role=="vdpa")] | length' /tmp/ovsci-facts.json)
for i in $(seq 1 60); do
  # One line: read only consumes a single line, so keep k/f/v space-joined.
  out=$(kubectl get node "$NODE" -o json | jq -r '[.status.allocatable["ovsci.io/vf-kernel"] // "0",
                                                    .status.allocatable["ovsci.io/vf-vfio"] // "0",
                                                    .status.allocatable["ovsci.io/vf-vdpa"] // "0"] | join(" ")')
  read -r k f v <<<"$out"
  ok=true
  [[ ${want[vf-kernel]:-x} == x || ${want[vf-kernel]} == "$k" ]] || ok=false
  [[ ${want[vf-vfio]:-x} == x || ${want[vf-vfio]} == "$f" ]] || ok=false
  [[ ${want[vf-vdpa]:-x} == x || ${want[vf-vdpa]} == "$v" ]] || ok=false
  if $ok; then
    log "allocatable: $out (wanted: $(for key in "${!want[@]}"; do printf '%s=%s ' "$key" "${want[$key]}"; done))"
    break
  fi
  sleep 5
  [[ $i -lt 60 ]] || { kubectl -n kube-system logs daemonset/kube-sriov-device-plugin --tail=50; die "allocatable resources never appeared: $out"; }
done

log "Kubernetes provisioning complete"
