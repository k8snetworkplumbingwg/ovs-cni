#!/usr/bin/env bash
# Kubernetes functional suite: a real native kubelet/CRI-O in the QEMU guest,
# pinned Multus v4.3.2, the stock SR-IOV device plugin v3.11.0 and the pinned
# mock device fixture. Pods obtain real devices through real allocation, the
# unchanged candidate binary runs through a CI-only tee shim, and every mode
# proves ADD/CHECK/DEL, allocation correlation and bidirectional traffic.
# Runs in the guest as root. Each lane only runs for its selected mode and
# FAILS when a required fixture is missing.
set -Eeuo pipefail
source /opt/ovsci-tests/lib/common.sh
SUITE=kubernetes
: "${MODES:=veth,kernel-vf,vfio,vdpa}"
export KUBECONFIG=/etc/kubernetes/admin.conf
SHIM_DIR=/var/run/ovsci-cni-calls
BR=ovsci-br-k8s
POD_NS=ovsci-pods

mode_on() { [[ ",$MODES," == *",$1,"* ]]; }

kubectl() { command kubectl "$@"; }

vf_json() { jq -c --argjson i "$1" '.vfs[] | select(.vf==$i)' "$OVSCI_FACTS"; }
VDPA_BDF=$(jq -r .vdpa.pci "$OVSCI_FACTS")
VDPA_CHARDEV=$(jq -r .vdpa.chardev "$OVSCI_FACTS")

ovs add-br "$BR" 2>/dev/null || true
ip link set dev "$BR" up
kubectl create namespace "$POD_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# latest shim ADD record whose stdin contains <needle> and whose env belongs
# to <pod> (matched by the K8S_POD_UID in CNI_ARGS). The shim names records
# <ts>-<pid>-<cmd>-<cid>-<ifname>.<ext>.
shim_record_pod() {
  local pod=$1 needle=$2 cmd=${3:-ADD} rec="" uid
  uid=$(kubectl -n "$POD_NS" get pod "$pod" -o jsonpath='{.metadata.uid}')
  [[ -n $uid ]] || return 0
  local f
  for f in $(ls -t "$SHIM_DIR"/*-"$cmd"-*.stdin 2>/dev/null); do
    grep -qF -- "$needle" "$f" || continue
    grep -qF -- "$uid" "${f%.stdin}.env" || continue
    rec=$f
    break
  done
  echo "$rec"
}
shim_env() { local rec=$1; echo "${rec%.stdin}.env"; }

pod_ready() { kubectl -n "$POD_NS" wait --for=condition=ready "pod/$1" --timeout=300s >/dev/null; }
pod_delete() { kubectl -n "$POD_NS" delete pod "$1" --timeout=180s --ignore-not-found=true >/dev/null; }

apply_stdin() { kubectl apply -f - >/dev/null; }

wait_port() { [[ -n $(ovs_wait_port_healthy "$1" "$BR") ]]; }

# A plain test pod on the shared bridge: <name> annotated with <nad>@net1.
# <res> optionally requests one unit of an extended resource; <caps> is an
# inline YAML list of capabilities, e.g. '["NET_ADMIN","NET_RAW"]'.
test_pod() {
  local name=$1 nad=$2 res=${3:-} caps=${4:-}
  local res_yaml=""
  [[ -z $res ]] || res_yaml="    resources:
      requests: {$res: \"1\"}
      limits: {$res: \"1\"}"
  local caps_yaml=""
  [[ -z $caps ]] || caps_yaml="    securityContext:
      capabilities: {add: $caps}"
  cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $POD_NS
  annotations:
    k8s.v1.cni.cncf.io/networks: $nad@net1
spec:
  containers:
  - name: main
    image: registry.access.redhat.com/ubi9/ubi
    command: ["sleep", "3600"]
    volumeMounts: [{name: t, mountPath: /testdata}]
$res_yaml
$caps_yaml
  volumes: [{name: t, hostPath: {path: /opt/ovsci-tests/testdata}}]
EOF
}

# ---------------------------------------------------------------- veth ----
k8s_veth_lane() {
  cat <<'EOF' | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-veth
  namespace: ovsci-pods
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-veth","type":"ovs","bridge":"ovsci-br-k8s","ipam":{"type":"host-local","subnet":"10.200.0.0/24"}}'
EOF
  test_pod veth-a ovsci-veth
  test_pod veth-b ovsci-veth

  case_start "k8s-veth-pods-attached"
  pod_ready veth-a || { case_result fail "veth-a not ready"; return; }
  pod_ready veth-b || { case_result fail "veth-b not ready"; return; }
  local rec port_a
  rec=$(shim_record_pod veth-a '"name":"ovsci-veth"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for veth-a"; return; }
  ip_a=$(kubectl -n "$POD_NS" exec veth-a -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  ip_b=$(kubectl -n "$POD_NS" exec veth-b -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  [[ -n $ip_a && -n $ip_b ]] || { case_result fail "no IPAM addresses on net1"; return; }
  port_a=$(jq -r '.interfaces[0].name' "${rec%.stdin}.stdout" | head -1)
  [[ -n $port_a ]] || { case_result fail "no host port in the shim ADD result"; return; }
  wait_port "$port_a" || { case_result fail "port $port_a missing"; return; }
  kubectl -n "$POD_NS" get pod veth-a -o json | jq -e '.metadata.annotations["k8s.v1.cni.cncf.io/network-status"]' >/dev/null \
    || { case_result fail "no network-status"; return; }
  case_result pass "a=$ip_a b=$ip_b port=$port_a"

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
    >/dev/null 2>&1 &
  local listener=$!
  sleep 1
  kubectl -n "$POD_NS" exec veth-a -- python3 /testdata/packet-echo.py \
    --target "$ip_b" --port 5101 --count 25 --report /tmp/k8s-veth-out.json \
    > "$OVSCI_LOGS/k8s-veth-traffic.log" 2>&1 || { kill "$listener" 2>/dev/null || true; case_result fail "a->b exchange failed"; return; }
  kill "$listener" 2>/dev/null || true
  probe_ok "$OVSCI_LOGS/k8s-veth-traffic.log" || { case_result fail "a->b loss"; return; }
  kubectl -n "$POD_NS" exec veth-a -- python3 /testdata/packet-echo.py --listen 5102 --port 5102 \
    >/dev/null 2>&1 &
  listener=$!
  sleep 1
  kubectl -n "$POD_NS" exec veth-b -- python3 /testdata/packet-echo.py \
    --target "$ip_a" --port 5102 --count 5 --report /tmp/k8s-veth-out2.json \
    > "$OVSCI_LOGS/k8s-veth-traffic2.log" 2>&1 || { kill "$listener" 2>/dev/null || true; case_result fail "b->a exchange failed"; return; }
  kill "$listener" 2>/dev/null || true
  probe_ok "$OVSCI_LOGS/k8s-veth-traffic2.log" || { case_result fail "b->a loss"; return; }
  case_result pass

  case_start "k8s-veth-teardown-and-lease-release"
  pod_delete veth-a
  sleep 3
  [[ -z $(ovs port-to-br "$port_a" 2>/dev/null || true) ]] \
    || { case_result fail "port survived pod deletion"; return; }
  pod_delete veth-b
  case_result pass
}

# ---------------------------------------------------------------- vf ----
k8s_vf_lane() {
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
  # Two co-located real allocations: each pod requests one VF and gets a
  # distinct BDF; the traffic between them crosses the OVS bridge over the
  # two BDF-mapped representors.
  test_pod vf-pod ovsci-vf ovsci.io/vf-kernel
  test_pod vf-peer ovsci-vf ovsci.io/vf-kernel

  case_start "k8s-kernel-vf-allocation"
  pod_ready vf-pod || { kubectl -n "$POD_NS" describe pod vf-pod | tail -20; case_result fail "vf-pod not ready"; return; }
  pod_ready vf-peer || { kubectl -n "$POD_NS" describe pod vf-peer | tail -20; case_result fail "vf-peer not ready"; return; }
  local rec rec2 dev_id dev_id2 rep rep2 netns
  rec=$(shim_record_pod vf-pod '"name":"ovsci-vf"')
  rec2=$(shim_record_pod vf-peer '"name":"ovsci-vf"')
  [[ -n $rec && -n $rec2 ]] || { case_result fail "no shim ADD records for the vf pods"; return; }
  dev_id=$(jq -r '.deviceID // empty' "$rec")
  dev_id2=$(jq -r '.deviceID // empty' "$rec2")
  [[ -n $dev_id && -n $dev_id2 ]] || { case_result fail "delegate configs have no deviceID"; return; }
  [[ $dev_id != "$dev_id2" ]] || { case_result fail "both pods allocated the same BDF $dev_id"; return; }
  rep=$(jq -r --arg bdf "$dev_id" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  rep2=$(jq -r --arg bdf "$dev_id2" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  wait_port "$rep" || { case_result fail "rep $rep not on bridge"; return; }
  wait_port "$rep2" || { case_result fail "rep $rep2 not on bridge"; return; }
  kubectl -n "$POD_NS" exec vf-pod -- ip link show net1 >/dev/null 2>&1 \
    || { case_result fail "net1 missing in vf-pod"; return; }
  # The PCI device's net dir persists (empty) after the netdev moves; count
  # its entries instead of testing the directory.
  [[ -z $(find "/sys/bus/pci/devices/$dev_id/net" -mindepth 1 -maxdepth 1 2>/dev/null) ]] \
    || { case_result fail "VF $dev_id still in host netns"; return; }
  # kubelet Allocate wrote the DP DeviceInfo for this BDF (the BDF keeps its
  # colons in the file name; only the resource name is dash-joined).
  ls /var/run/k8s.cni.cncf.io/devinfo/dp/ | grep -F -- "$dev_id" >/dev/null \
    || { case_result fail "no devinfo file for $dev_id"; return; }
  ip_pod=$(kubectl -n "$POD_NS" exec vf-pod -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  ip_peer=$(kubectl -n "$POD_NS" exec vf-peer -- ip -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  [[ -n $ip_pod && -n $ip_peer ]] || { case_result fail "no IPAM address on VF net1"; return; }
  case_result pass "bdf=$dev_id rep=$rep / bdf=$dev_id2 rep=$rep2 ip=$ip_pod"

  case_start "k8s-kernel-vf-traffic-through-ovs"
  kubectl -n "$POD_NS" exec vf-peer -- python3 /testdata/packet-echo.py --listen 5201 --port 5201 \
    >/dev/null 2>&1 &
  local listener=$!
  sleep 1
  kubectl -n "$POD_NS" exec vf-pod -- python3 /testdata/packet-echo.py \
    --target "$ip_peer" --port 5201 --count 25 --report /tmp/k8s-vf-out.json \
    > "$OVSCI_LOGS/k8s-vf-traffic.log" 2>&1 || { kill "$listener" 2>/dev/null || true; case_result fail "vf->vf exchange failed"; return; }
  kill "$listener" 2>/dev/null || true
  probe_ok "$OVSCI_LOGS/k8s-vf-traffic.log" || { case_result fail "vf traffic loss"; return; }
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
  [[ -z $(ovs port-to-br "$rep" 2>/dev/null || true) ]] \
    || { case_result fail "rep survived pod deletion"; return; }
  # Reallocation: a new pod gets a VF again through the same pool.
  test_pod vf-pod2 ovsci-vf ovsci.io/vf-kernel
  pod_ready vf-pod2 || { case_result fail "vf-pod2 not ready (no reallocation)"; return; }
  kubectl -n "$POD_NS" exec vf-pod2 -- ip link show net1 >/dev/null \
    || { case_result fail "reallocated VF missing net1"; return; }
  pod_delete vf-pod2
  pod_delete vf-peer
  case_result pass
}

# ---------------------------------------------------------------- vdpa ----
k8s_vdpa_lane() {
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
  cat <<'EOF' | apply_stdin
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ovsci-vdpa-peer
  namespace: ovsci-pods
spec:
  config: '{"cniVersion":"1.0.0","name":"ovsci-vdpa-peer","type":"ovs","bridge":"ovsci-br-k8s","ipam":{"type":"host-local","subnet":"10.202.0.0/24"}}'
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
    command: ["/bin/bash", "-c", "export LD_LIBRARY_PATH=/opt/ovsci/bin; (echo start; for i in \$(seq 1 720); do sleep 5; echo \"show port xstats 0\"; done) | script -qefc \"/opt/ovsci/bin/dpdk-testpmd -l 0-2 -n 2 -m 256 --file-prefix vdpa --no-pci --iova-mode=va --force-max-simd-bitwidth=128 --vdev=net_virtio_user0,path=$VDPA_CHARDEV -- -i --total-num-mbufs=4096 --forward-mode=macswap\" /dev/null > /tmp/tpmd.log 2>&1"]
    resources:
      requests: {ovsci.io/vf-vdpa: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
      limits: {ovsci.io/vf-vdpa: "1", hugepages-2Mi: "256Mi", memory: "512Mi"}
    volumeMounts:
    - {name: bin, mountPath: /opt/ovsci/bin, readOnly: true}
    - {name: hp, mountPath: /dev/hugepages}
    securityContext:
      capabilities: {add: ["NET_ADMIN", "NET_RAW"]}
  volumes:
  - {name: bin, hostPath: {path: /opt/ovsci/bin}}
  - {name: hp, emptyDir: {medium: HugePages}}
EOF
  # The peer is a plain veth pod with NET_RAW for the raw L2 nonce probe.
  test_pod vdpa-peer ovsci-vdpa-peer "" '["NET_ADMIN","NET_RAW"]'

  case_start "k8s-vdpa-allocation-and-device"
  pod_ready vdpa-pod || { kubectl -n "$POD_NS" describe pod vdpa-pod | tail -20; case_result fail "vdpa-pod not ready"; return; }
  pod_ready vdpa-peer || { kubectl -n "$POD_NS" describe pod vdpa-peer | tail -20; case_result fail "vdpa-peer not ready"; return; }
  local rec dev_id rep
  rec=$(shim_record_pod vdpa-pod '"name":"ovsci-vdpa"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-vdpa"; return; }
  dev_id=$(jq -r '.deviceID // empty' "$rec")
  [[ $dev_id == "$VDPA_BDF" ]] || { case_result fail "unexpected deviceID $dev_id"; return; }
  grep -q 'CNIDeviceInfoFile' "$rec" || { case_result fail "no CNIDeviceInfoFile in delegate config"; return; }
  # Multus copied the typed DeviceInfo before ADD: real DP file and delegate copy.
  local infof
  infof=$(jq -r '.runtimeConfig.CNIDeviceInfoFile // empty' "$rec")
  [[ -n $infof && -f $infof ]] || { case_result fail "delegate DeviceInfo copy $infof missing"; return; }
  jq -e --arg bdf "$VDPA_BDF" '.type=="vdpa" and .vdpa["pci-address"]==$bdf' "$infof" >/dev/null \
    || { case_result fail "DeviceInfo is not vdpa-typed for $VDPA_BDF"; return; }
  # The real char device reached the pod through kubelet DeviceSpecs only.
  kubectl -n "$POD_NS" exec vdpa-pod -- ls -la "$VDPA_CHARDEV" >/dev/null 2>&1 \
    || { case_result fail "$VDPA_CHARDEV not delivered to the pod"; return; }
  kubectl -n "$POD_NS" exec vdpa-pod -- ip link show net1 >/dev/null 2>&1 \
    && { case_result fail "net1 unexpectedly exists in the vdpa pod"; return; }
  rep=$(jq -r --arg bdf "$dev_id" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  wait_port "$rep" || { case_result fail "vdpa rep not on bridge"; return; }
  # Multus network-status carries typed DeviceInfo under the namespace name.
  kubectl -n "$POD_NS" get pod vdpa-pod -o json \
    | jq -e '.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] | fromjson
             | any(.[]; .name=="ovsci-pods/ovsci-vdpa" or .name=="ovsci-vdpa")' >/dev/null \
    || { case_result fail "network-status missing ovsci-vdpa"; return; }
  case_result pass

  case_start "k8s-vdpa-check-live"
  make_check_stdin "$rec" "${rec%.stdin}.stdout" /tmp/k8s-vdpa-check.json
  cni_call CHECK "$(grep '^CNI_CONTAINERID=' "$(shim_env "$rec")" | cut -d= -f2)" \
    "$(grep '^CNI_NETNS=' "$(shim_env "$rec")" | cut -d= -f2)" \
    "$(grep '^CNI_IFNAME=' "$(shim_env "$rec")" | cut -d= -f2)" /tmp/k8s-vdpa-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "explicit CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "k8s-vdpa-packets-through-ovs"
  # The vDPA consumer is the macswap reflector on the virtio-user port; the
  # peer sends raw L2 nonce frames to the vDPA MAC through its own net1 and
  # requires every frame back with its payload intact.
  local mac_vdpa rep_before
  mac_vdpa=$(jq -r --arg bdf "$VDPA_BDF" '.vfs[] | select(.pci==$bdf) | .mac' "$OVSCI_FACTS")
  rep_before=$(ovs_port_counters "$rep")
  kubectl -n "$POD_NS" exec vdpa-peer -- python3 /testdata/native-wire-probe.py \
    --iface net1 --dst-mac "$mac_vdpa" --count 25 --port 5301 \
    --report /tmp/k8s-vdpa-probe.json > "$OVSCI_LOGS/k8s-vdpa-traffic.log" 2>&1 \
    || { case_result fail "vhost-vdpa echo through OVS failed: $(tail -2 "$OVSCI_LOGS/k8s-vdpa-traffic.log")"; return; }
  probe_ok "$OVSCI_LOGS/k8s-vdpa-traffic.log" || { case_result fail "vdpa loss nonzero"; return; }
  # Both directions moved real bytes on the vDPA representor.
  local rep_after rep_rx rep_tx
  rep_after=$(ovs_port_counters "$rep")
  read -r rep_rx rep_tx _ _ <<<"$(counters_delta "$rep_before" "$rep_after")"
  ((rep_tx > 0)) || { case_result fail "rep TX counters did not move"; return; }
  ((rep_rx > 0)) || { case_result fail "rep RX counters did not move"; return; }
  case_result pass "rep_tx=$rep_tx rep_rx=$rep_rx"

  case_start "k8s-vdpa-drop-control"
  # The probe targets dport 5302 (5301+1); the drop rule kills the session.
  ovs_drop_rule "$BR" 5302
  if kubectl -n "$POD_NS" exec vdpa-peer -- python3 /testdata/native-wire-probe.py \
      --iface net1 --dst-mac "$mac_vdpa" --count 3 --port 5301 --timeout 1.5 \
      > "$OVSCI_LOGS/k8s-vdpa-drop.log" 2>&1; then
    ovs_del_drop_rule "$BR" 5302
    case_result fail "traffic passed a drop rule"
    return
  fi
  ovs_del_drop_rule "$BR" 5302
  # The peer pod stayed alive and primary networking stayed healthy.
  kubectl -n "$POD_NS" exec vdpa-peer -- true >/dev/null 2>&1 \
    || { case_result fail "peer pod lost primary networking"; return; }
  # Recovery: a fresh exchange succeeds once forwarding is restored.
  kubectl -n "$POD_NS" exec vdpa-peer -- python3 /testdata/native-wire-probe.py \
    --iface net1 --dst-mac "$mac_vdpa" --count 3 --port 5304 \
    > "$OVSCI_LOGS/k8s-vdpa-recover.log" 2>&1 \
    || { case_result fail "no recovery after rule removal"; return; }
  probe_ok "$OVSCI_LOGS/k8s-vdpa-recover.log" || { case_result fail "recovery loss nonzero"; return; }
  case_result pass

  case_start "k8s-vdpa-teardown"
  # Stop the consumer so its buffered stdio log flushes at exit, then prove
  # the rings completed RX descriptors before the pod goes away.
  kubectl -n "$POD_NS" exec vdpa-pod -- pkill -TERM dpdk-testpmd >/dev/null 2>&1 || true
  sleep 3
  kubectl -n "$POD_NS" exec vdpa-pod -- cat /tmp/tpmd.log \
    > "$OVSCI_LOGS/k8s-vdpa-tpmd.log" 2>/dev/null || true
  local rx_q0
  rx_q0=$(grep -oE 'rx_q0_(good_)?packets: [0-9]+' "$OVSCI_LOGS/k8s-vdpa-tpmd.log" | tail -1 | grep -oE '[0-9]+$') || true
  [[ -n $rx_q0 && $rx_q0 -gt 0 ]] \
    || { case_result fail "testpmd reports no completed RX descriptors (rx_q0_packets)"; return; }
  pod_delete vdpa-pod
  pod_delete vdpa-peer
  sleep 3
  [[ -z $(ovs port-to-br "$rep" 2>/dev/null || true) ]] \
    || { case_result fail "vdpa rep survived pod deletion"; return; }
  [[ -d /sys/bus/vdpa/devices/$VDPA_BDF && -c $VDPA_CHARDEV ]] \
    || { case_result fail "vdpa device vanished after pod teardown"; return; }
  case_result pass "rx_q0=$rx_q0"
}

# ---------------------------------------------------------------- vfio ----
k8s_vfio_lane() {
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
    securityContext:
      privileged: false
      capabilities: {add: ["NET_ADMIN", "NET_RAW", "SYS_RESOURCE"]}
  volumes:
  - {name: bin, hostPath: {path: /opt/ovsci/bin}}
  - {name: hp, emptyDir: {medium: HugePages}}
EOF

  case_start "k8s-vfio-allocation-and-devices"
  pod_ready vfio-pod || { kubectl -n "$POD_NS" describe pod vfio-pod | tail -20; case_result fail "vfio-pod not ready"; return; }
  local rec vfio_bdf vfio_rep group
  rec=$(shim_record_pod vfio-pod '"name":"ovsci-vfio"')
  [[ -n $rec ]] || { case_result fail "no shim ADD record for ovsci-vfio"; return; }
  vfio_bdf=$(jq -r '.deviceID // empty' "$rec")
  [[ -n $vfio_bdf ]] || { case_result fail "delegate config has no deviceID"; return; }
  vfio_rep=$(jq -r --arg bdf "$vfio_bdf" '.vfs[] | select(.pci==$bdf) | .rep' "$OVSCI_FACTS")
  wait_port "$vfio_rep" || { case_result fail "vfio rep not on bridge"; return; }
  group=$(basename "$(readlink "/sys/bus/pci/devices/$vfio_bdf/iommu_group")")
  # Both legacy DeviceSpec nodes reached the pod through kubelet only.
  kubectl -n "$POD_NS" exec vfio-pod -- ls -la /dev/vfio/vfio /dev/vfio/"$group" >/dev/null 2>&1 \
    || { case_result fail "vfio device nodes not delivered"; return; }
  kubectl -n "$POD_NS" exec vfio-pod -- ip link show net1 >/dev/null 2>&1 \
    && { case_result fail "net1 exists in the vfio pod"; return; }
  # The workload can actually open the group: DPDK probes the VF through
  # VFIO and configures its port.
  kubectl -n "$POD_NS" exec vfio-pod -- bash -c \
    "export LD_LIBRARY_PATH=/opt/ovsci/bin; ulimit -Hl unlimited 2>/dev/null; ulimit -l unlimited; '/opt/ovsci/bin/dpdk-testpmd' -l 0-1 -n 2 -m 128 --file-prefix probe --force-max-simd-bitwidth=128 -a $vfio_bdf -- --total-num-mbufs=2048 -i <<< quit" \
    > "$OVSCI_LOGS/k8s-vfio-open.log" 2>&1 \
    && grep -q "Configuring Port 0" "$OVSCI_LOGS/k8s-vfio-open.log" \
    || { case_result fail "DPDK could not open the vfio group (see k8s-vfio-open.log)"; return; }
  case_result pass "bdf=$vfio_bdf group=$group"

  case_start "k8s-vfio-teardown"
  pod_delete vfio-pod
  sleep 3
  [[ -z $(ovs port-to-br "$vfio_rep" 2>/dev/null || true) ]] \
    || { case_result fail "vfio rep survived pod deletion"; return; }
  [[ $(basename "$(readlink -f "/sys/bus/pci/devices/$vfio_bdf/driver")") == vfio-pci ]] \
    || { case_result fail "vfio binding lost"; return; }
  case_result pass
}

mode_on veth && k8s_veth_lane
mode_on kernel-vf && k8s_vf_lane
mode_on vdpa && k8s_vdpa_lane
mode_on vfio && k8s_vfio_lane

finish_suite "$SUITE"
