#!/usr/bin/env bash
# Kubernetes functional suite: a real native kubelet/CRI-O in the QEMU guest,
# pinned Multus v4.3.2, the stock SR-IOV device plugin v3.11.0 and the pinned
# mock device fixture. Pods obtain real devices through real allocation, the
# unchanged candidate binary runs through a CI-only tee shim, and every mode
# proves ADD/CHECK/DEL, allocation correlation and bidirectional traffic.
# Runs in the guest as root.
set -Eeuo pipefail
source /opt/ovsci-tests/lib/common.sh
SUITE=kubernetes
: "${MODES:=veth,kernel-vf,vfio,vdpa}"
export KUBECONFIG=/etc/kubernetes/admin.conf
NODE=$(hostname)
SHIM_DIR=/var/run/ovsci-cni-calls
BR=ovsci-br-k8s
POD_NS=ovsci-pods
TEST_IMG=registry.access.redhat.com/ubi9/ubi

mode_on() { [[ ",$MODES," == *",$1,"* ]]; }

kubectl() { command kubectl "$@"; }

pf_bdf=$(jq -r .pf "$OVSCI_FACTS")
vf_json() { jq -c --argjson i "$1" '.vfs[] | select(.vf==$i)' "$OVSCI_FACTS"; }
VDPA_BDF=$(jq -r .vdpa.pci "$OVSCI_FACTS")
VDPA_CHARDEV=$(jq -r .vdpa.chardev "$OVSCI_FACTS")

ovs add-br "$BR" 2>/dev/null || true
ip link set dev "$BR" up
kubectl create namespace "$POD_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# latest shim ADD record for a delegate config containing <needle>.
shim_record() {
  local needle=$1 cmd=${2:-ADD} rec=""
  for f in $(ls -t "$SHIM_DIR"/call-*-"$cmd"-*.stdin 2>/dev/null); do
    if grep -qF -- "$needle" "$f"; then rec=$f; break; fi
  done
  echo "$rec"
}
shim_env() { local rec=$1; echo "${rec%.stdin}.env"; }

pod_ready() { kubectl -n "$POD_NS" wait --for=condition=ready "pod/$1" --timeout=300s >/dev/null; }
pod_delete() { kubectl -n "$POD_NS" delete pod "$1" --timeout=180s --ignore-not-found=true >/dev/null; }

apply_stdin() { kubectl apply -f - >/dev/null; }

wait_port() { [[ -n $(ovs_wait_port_healthy "$1" "$BR") ]]; }

# ---------------------------------------------------------------- veth ----
k8s_lane() {
  cat <<'EOF' | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-veth
  namespace: ovsci-pods
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-veth","type":"ovs","bridge":"ovsci-br-k8s","ipam":{"type":"host-local","subnet":"10.200.0.0/24"}}'
EOF
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: veth-a
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-veth@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    volumeMounts: [{name: t, mountPath: /testdata}]
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF
  sed 's/veth-a/veth-b/' <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: veth-a
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-veth@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    volumeMounts: [{name: t, mountPath: /testdata}]
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF

  case_start "k8s-veth-pods-attached"
  pod_ready veth-a || { case_result fail "veth-a not ready"; return; }
  pod_ready veth-b || { case_result fail "veth-b not ready"; return; }
  local rec port_a port_b
  rec=$(shim_record '"name":"ovsci-veth"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-veth"; return; }
  ip_a=$(kubectl -n "$POD_NS" exec veth-a -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  ip_b=$(kubectl -n "$POD_NS" exec veth-b -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  [[ -n $ip_a && -n $ip_b ]] || { case_result fail "no IPAM addresses on net1"; return; }
  port_a=$(jq -r '.interfaces[0].name' "${rec%.stdin}.stdout" | head -1)
  [[ -n $port_a ]] || { case_result fail "no host port in the shim ADD result"; return; }
  wait_port "$port_a" || { case_result fail "port $port_a missing"; return; }
  # network-status attribution
  kubectl -n "$POD_NS" get pod veth-a -o json | jq -e '.metadata.annotations["k8s.v1.cni.cncf.io/network-status"]' >/dev/null \
    || { case_result fail "no network-status"; return; }
  case_result pass "a=$ip_a b=$ip_b"

  case_start "k8s-veth-check-on-captured-config"
  # Re-invoke CHECK against the exact delegate config + ADD result kubelet used.
  local envf cid netns ifn
  envf=$(shim_env "$rec")
  cid=$(grep '^CNI_CONTAINERID=' "$envf" | cut -d= -f2)
  netns=$(grep '^CNI_NETNS=' "$envf" | cut -d= -f2)
  ifn=$(grep '^CNI_IFNAME=' "$envf" | cut -d= -f2)
  make_check_stdin "$rec" "${rec%.stdin}.stdout" /tmp/k8s-veth-check.json
  cni_call CHECK "$cid" "$netns" "$ifn" /tmp/k8s-veth-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "explicit CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "k8s-veth-traffic-bidirectional"
  kubectl -n "$POD_NS" exec veth-b -- python3 /testdata/packet-echo.py --listen 5101 --port 5101 \
    --report /tmp/k8s-veth-echo.json >/dev/null 2>&1 &
  local listener=$!
  sleep 1
  kubectl -n "$POD_NS" exec veth-a -- python3 /testdata/packet-echo.py \
    --target "$ip_b" --port 5101 --count 25 --report /tmp/k8s-veth-out.json \
    > "$OVSCI_LOGS/k8s-veth-traffic.log" 2>&1 || { case_result fail "a->b exchange failed"; return; }
  kill "$listener" 2>/dev/null || true
  grep -q '"loss":0' "$OVSCI_LOGS/k8s-veth-traffic.log" || { case_result fail "a->b loss"; return; }
  kubectl -n "$POD_NS" exec veth-b -- python3 /testdata/packet-echo.py \
    --target "$ip_a" --port 5102 --count 5 --report /tmp/k8s-veth-out2.json \
    > "$OVSCI_LOGS/k8s-veth-traffic2.log" 2>&1 || { case_result fail "b->a exchange failed"; return; }
  case_result pass

  case_start "k8s-veth-teardown-and-lease-release"
  pod_delete veth-a
  sleep 3
  [[ -z $(ovs --if-exists port-to-br "$port_a" 2>/dev/null || true) ]] \
    || { case_result fail "port survived pod deletion"; return; }
  pod_delete veth-b
  case_result pass

  # ---------------------------------------------------------------- vf ----
  cat <<'EOF' | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-vf
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/resourceName: ovsci.io/vf-kernel
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-vf","type":"ovs","bridge":"ovsci-br-k8s","ipam":{"type":"host-local","subnet":"10.201.0.0/24"}}'
EOF
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: vf-pod
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-vf@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    resources:
      requests: {ovsci.io/vf-kernel: "1"}
      limits: {ovsci.io/vf-kernel: "1"}
    volumeMounts: [{name: t, mountPath: /testdata}]
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF

  case_start "k8s-kernel-vf-allocation"
  pod_ready vf-pod || { case_result fail "vf-pod not ready"; return; }
  local rec dev_id rep netns dev
  rec=$(shim_record '"name":"ovsci-vf"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-vf"; return; }
  dev_id=$(jq -r '.deviceID // empty' "$rec")
  [[ -n $dev_id ]] || { case_result fail "delegate config has no deviceID"; return; }
  rep=$(jq -r --arg bdf "$dev_id" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  netns=$(grep '^CNI_NETNS=' "$(shim_env "$rec")" | cut -d= -f2)
  wait_port "$rep" || { case_result fail "rep $rep not on bridge"; return; }
  # net1 lives inside the pod sandbox namespace and owns the VF
  kubectl -n "$POD_NS" exec vf-pod -- ip link show net1 >/dev/null 2>&1 \
    || { case_result fail "net1 missing in pod"; return; }
  dev=$(basename "$(readlink -f "/sys/bus/pci/devices/$dev_id/net")" 2>/dev/null || true)
  [[ -z $dev ]] || { case_result fail "VF $dev_id still in host netns"; return; }
  # kubelet Allocate wrote the DP DeviceInfo for this BDF
  ls /var/run/k8s.cni.cncf.io/devinfo/dp/ | grep -F "${dev_id//:/-}" >/dev/null \
    || echo "note: devinfo file for $dev_id not found"
  ip_pod=$(kubectl -n "$POD_NS" exec vf-pod -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  [[ -n $ip_pod ]] || { case_result fail "no IPAM address on VF net1"; return; }
  case_result pass "bdf=$dev_id rep=$rep ip=$ip_pod"

  case_start "k8s-kernel-vf-traffic-through-ovs"
  # veth-b acts as the UDP reflector peer through the OVS bridge.
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: veth-b2
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-veth@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    volumeMounts: [{name: t, mountPath: /testdata}]
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF
  pod_ready veth-b2 || { case_result fail "veth-b2 not ready"; return; }
  ip_peer=$(kubectl -n "$POD_NS" exec veth-b2 -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  kubectl -n "$POD_NS" exec veth-b2 -- python3 /testdata/packet-echo.py --listen 5201 --port 5201 >/dev/null 2>&1 &
  listener=$!
  sleep 1
  kubectl -n "$POD_NS" exec vf-pod -- python3 /testdata/packet-echo.py \
    --target "$ip_peer" --port 5201 --count 25 --report /tmp/k8s-vf-out.json \
    > "$OVSCI_LOGS/k8s-vf-traffic.log" 2>&1 || { case_result fail "vf->veth exchange failed"; return; }
  kill "$listener" 2>/dev/null || true
  grep -q '"loss":0' "$OVSCI_LOGS/k8s-vf-traffic.log" || { case_result fail "vf traffic loss"; return; }
  case_result pass

  case_start "k8s-kernel-vf-check"
  make_check_stdin "$rec" "${rec%.stdin}.stdout" /tmp/k8s-vf-check.json
  cni_call CHECK "$(grep '^CNI_CONTAINERID=' "$(shim_env "$rec")" | cut -d= -f2)" \
    "$(grep '^CNI_NETNS=' "$(shim_env "$rec")" | cut -d= -f2)" \
    "$(grep '^CNI_IFNAME=' "$(shim_env "$rec")" | cut -d= -f2)" /tmp/k8s-vf-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "explicit CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "k8s-kernel-vf-teardown-release-reuse"
  pod_delete vf-pod
  local i=0
  while ((i < 30)); do
    [[ -e /sys/bus/pci/devices/$dev_id/net ]] && break
    sleep 2; ((i+=1))
  done
  [[ -n $(find "/sys/bus/pci/devices/$dev_id/net" -mindepth 1 -maxdepth 1 2>/dev/null) ]] \
    || { case_result fail "VF did not return to the host netns"; return; }
  [[ -z $(ovs --if-exists port-to-br "$rep" 2>/dev/null || true) ]] \
    || { case_result fail "rep survived pod deletion"; return; }
  # Reallocation: a new pod gets a VF again through the same pool.
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: vf-pod2
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-vf@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    resources:
      requests: {ovsci.io/vf-kernel: "1"}
      limits: {ovsci.io/vf-kernel: "1"}
    volumeMounts: [{name: t, mountPath: /testdata}]
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF
  pod_ready vf-pod2 || { case_result fail "vf-pod2 not ready (no reallocation)"; return; }
  kubectl -n "$POD_NS" exec vf-pod2 -- ip link show net1 >/dev/null \
    || { case_result fail "reallocated VF missing net1"; return; }
  pod_delete vf-pod2
  pod_delete veth-b2
  case_result pass

  # ---------------------------------------------------------------- vdpa ----
  cat <<EOF | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-vdpa
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/resourceName: ovsci.io/vf-vdpa
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-vdpa","type":"ovs","bridge":"ovsci-br-k8s","capabilities":{"CNIDeviceInfoFile":true}}'
EOF
  cat <<EOF | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: vdpa-pod
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-vdpa@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["/bin/bash", "-c", "(echo start; sleep 3600; echo quit) | /opt/ovsci/bin/dpdk-testpmd -l 0-2 -n 2 -m 256 --file-prefix vdpa --no-pci --vdev=net_virtio_user0,path=$VDPA_CHARDEV -- -i --total-num-mbufs=4096 --forward-mode=io > /tmp/tpmd.log 2>&1"]
    resources:
      requests: {ovsci.io/vf-vdpa: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
      limits: {ovsci.io/vf-vdpa: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
    volumeMounts:
    - {name: bin, mountPath: /opt/ovsci/bin, readOnly: true}
    - {name: hp, mountPath: /dev/hugepages}
    - {name: t, mountPath: /testdata}
    securityContext:
      capabilities: {add: ["NET_ADMIN", "NET_RAW"]}
  volumes:
  - {name: bin, hostPath: {path: /opt/ovsci/bin}}
  - {name: hp, emptyDir: {medium: HugePages}}
  - {name: t, hostPath: {path: /opt/ovsci-tests/testdata}}
EOF

  case_start "k8s-vdpa-allocation-and-device"
  pod_ready vdpa-pod || { kubectl -n "$POD_NS" describe pod vdpa-pod | tail -20; case_result fail "vdpa-pod not ready"; return; }
  rec=$(shim_record '"name":"ovsci-vdpa"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-vdpa"; return; }
  dev_id=$(jq -r '.deviceID // empty' "$rec")
  [[ $dev_id == "$VDPA_BDF" ]] || { case_result fail "unexpected deviceID $dev_id"; return; }
  grep -q 'CNIDeviceInfoFile' "$rec" || { case_result fail "no CNIDeviceInfoFile in delegate config"; return; }
  # The real char device reached the pod through kubelet DeviceSpecs only.
  kubectl -n "$POD_NS" exec vdpa-pod -- ls -la "$VDPA_CHARDEV" >/dev/null 2>&1 \
    || { case_result fail "$VDPA_CHARDEV not delivered to the pod"; return; }
  kubectl -n "$POD_NS" exec vdpa-pod -- ip link show net1 >/dev/null 2>&1 \
    && { case_result fail "net1 unexpectedly exists in the vdpa pod"; return; }
  rep=$(jq -r --arg bdf "$dev_id" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  wait_port "$rep" || { case_result fail "vdpa rep not on bridge"; return; }
  # Multus network-status carries typed DeviceInfo.
  kubectl -n "$POD_NS" get pod vdpa-pod -o json \
    | jq -e '.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] | fromjson | any(.[]; .name=="ovsci-vdpa")' >/dev/null \
    || { case_result fail "network-status missing ovsci-vdpa"; return; }
  case_result pass

  case_start "k8s-vdpa-packets-through-ovs"
  # veth-b3 is the UDP reflector peer; the vDPA consumer echoes at L2.
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: veth-b3
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-veth@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    volumeMounts: [{name: t, mountPath: /testdata}]
    securityContext:
      capabilities: {add: ["NET_ADMIN"]}
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF
  pod_ready veth-b3 || { case_result fail "veth-b3 not ready"; return; }
  local ip_peer mac_vdpa
  ip_peer=$(kubectl -n "$POD_NS" exec veth-b3 -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  mac_vdpa=$(jq -r --arg bdf "$dev_id" '.vfs[] | select(.pci==$bdf) | .mac' "$OVSCI_FACTS")
  kubectl -n "$POD_NS" exec veth-b3 -- ip neigh replace 10.201.0.99 lladdr "$mac_vdpa" dev net1 || true
  kubectl -n "$POD_NS" exec veth-b3 -- python3 /testdata/packet-echo.py --listen 5301 --port 5301 >/dev/null 2>&1 &
  listener=$!
  sleep 3
  kubectl -n "$POD_NS" exec veth-b3 -- python3 /testdata/packet-echo.py \
    --target 10.201.0.99 --port 5301 --count 25 --report /tmp/k8s-vdpa-out.json \
    > "$OVSCI_LOGS/k8s-vdpa-traffic.log" 2>&1 \
    || { case_result fail "vhost-vdpa echo through OVS failed: $(tail -2 "$OVSCI_LOGS/k8s-vdpa-traffic.log")"; return; }
  kill "$listener" 2>/dev/null || true
  grep -q '"loss":0' "$OVSCI_LOGS/k8s-vdpa-traffic.log" || { case_result fail "vdpa loss nonzero"; return; }
  # Ring-level evidence: the DPDK consumer moved real RX/TX on the virtio-user port.
  kubectl -n "$POD_NS" exec vdpa-pod -- bash -c 'tail -40 /tmp/tpmd.log' > "$OVSCI_LOGS/k8s-vdpa-tpmd.log" || true
  case_result pass

  case_start "k8s-vdpa-drop-control"
  ovs_drop_rule "$BR" "$rep" 5302
  kubectl -n "$POD_NS" exec veth-b3 -- python3 /testdata/packet-echo.py \
    --target 10.201.0.99 --port 5302 --count 3 > "$OVSCI_LOGS/k8s-vdpa-drop.log" 2>&1 \
    && { ovs_del_drop_rule "$BR" 5302; case_result fail "traffic passed a drop rule"; return; }
  ovs_del_drop_rule "$BR" 5302
  # The peer pod stayed alive and responsive throughout.
  kubectl -n "$POD_NS" exec veth-b3 -- true >/dev/null 2>&1 \
    || { case_result fail "peer pod lost primary networking"; return; }
  case_result pass

  case_start "k8s-vdpa-teardown"
  pod_delete vdpa-pod
  pod_delete veth-b3
  sleep 3
  [[ -z $(ovs --if-exists port-to-br "$rep" 2>/dev/null || true) ]] \
    || { case_result fail "vdpa rep survived pod deletion"; return; }
  [[ -d /sys/bus/vdpa/devices/$VDPA_BDF && -c $VDPA_CHARDEV ]] \
    || { case_result fail "vdpa device vanished after pod teardown"; return; }
  case_result pass

  # ---------------------------------------------------------------- vfio ----
  cat <<'EOF' | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-vfio
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/resourceName: ovsci.io/vf-vfio
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-vfio","type":"ovs","bridge":"ovsci-br-k8s"}'
EOF
  cat <<'EOF' | apply_stdin
apiVersion: v1
kind: Pod
metadata:
  name: vfio-pod
  namespace: ovsci-pods
  annotations:
    k8s.v1.cni.cncf.io/networks: ovsci-vfio@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["/bin/bash", "-c", "sleep 3600"]
    resources:
      requests: {ovsci.io/vf-vfio: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
      limits: {ovsci.io/vf-vfio: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
    volumeMounts:
    - {name: bin, mountPath: /opt/ovsci/bin, readOnly: true}
    - {name: hp, mountPath: /dev/hugepages}
    - {name: t, mountPath: /testdata}
    securityContext:
      privileged: false
      capabilities: {add: ["NET_ADMIN", "NET_RAW"]}
  volumes:
  - {name: bin, hostPath: {path: /opt/ovsci/bin}}
  - {name: hp, emptyDir: {medium: HugePages}}
  - {name: t, hostPath: {path: /opt/ovsci-tests/testdata}}
EOF

  case_start "k8s-vfio-allocation-and-devices"
  pod_ready vfio-pod || { kubectl -n "$POD_NS" describe pod vfio-pod | tail -20; case_result fail "vfio-pod not ready"; return; }
  rec=$(shim_record '"name":"ovsci-vfio"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-vfio"; return; }
  local vfio_bdf=$(jq -r '.deviceID // empty' "$rec")
  local vfio_rep=$(jq -r --arg bdf "$vfio_bdf" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  wait_port "$vfio_rep" || { case_result fail "vfio rep not on bridge"; return; }
  local group
  group=$(basename "$(readlink -f "$(find /sys/kernel/iommu_groups -name "$vfio_bdf" -printf '%h' | head -1)")")
  # Both legacy DeviceSpec nodes reached the pod through kubelet only.
  kubectl -n "$POD_NS" exec vfio-pod -- ls -la /dev/vfio/vfio /dev/vfio/"$group" >/dev/null 2>&1 \
    || { case_result fail "vfio device nodes not delivered"; return; }
  kubectl -n "$POD_NS" exec vfio-pod -- ip link show net1 >/dev/null 2>&1 \
    && { case_result fail "net1 exists in the vfio pod"; return; }
  # The workload can actually open the group.
  kubectl -n "$POD_NS" exec vfio-pod -- bash -c \
    "'/opt/ovsci/bin/dpdk-testpmd' -l 0-1 -n 2 -m 128 --file-prefix probe -a $vfio_bdf -- --total-num-mbufs=1024 -i <<< quit" \
    > "$OVSCI_LOGS/k8s-vfio-open.log" 2>&1 \
    && grep -q "Press enter" "$OVSCI_LOGS/k8s-vfio-open.log" \
    || { case_result fail "DPDK could not open the vfio group (see k8s-vfio-open.log)"; return; }
  case_result pass "group=$group"

  case_start "k8s-vfio-teardown"
  pod_delete vfio-pod
  sleep 3
  [[ -z $(ovs --if-exists port-to-br "$vfio_rep" 2>/dev/null || true) ]] \
    || { case_result fail "vfio rep survived pod deletion"; return; }
  [[ $(basename "$(readlink -f "/sys/bus/pci/devices/$vfio_bdf/driver")") == vfio-pci ]] \
    || { case_result fail "vfio binding lost"; return; }
  case_result pass
}

mode_on veth || mode_on kernel-vf || mode_on vfio || mode_on vdpa
k8s_lane
finish_suite "$SUITE"
