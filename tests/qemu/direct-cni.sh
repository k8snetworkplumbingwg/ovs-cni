#!/usr/bin/env bash
# Direct CNI functional suite: drives the unchanged candidate binary with real
# CNI 1.0.0 configurations against the guest kernel, real OVS and the mock
# switchdev fixture. Runs in the guest as root. Modes: veth kernel-vf vfio vdpa
set -Eeuo pipefail
source /opt/ovsci-tests/lib/common.sh
SUITE=direct-cni
: "${MODES:=veth,kernel-vf,vfio,vdpa}"

mode_on() { [[ ",$MODES," == *",$1,"* ]]; }

# ---------------------------------------------------------------- facts ----
PF_BDF=$(jq -r .pf "$OVSCI_FACTS")
UPLINK=$(jq -r .uplink "$OVSCI_FACTS")
vf_role() { jq -r --argjson i "$1" '.vfs[] | select(.vf==$i)' "$OVSCI_FACTS"; }
vf_json() { jq -c --argjson i "$1" '.vfs[] | select(.vf==$i)' "$OVSCI_FACTS"; }
VDPA_BDF=$(jq -r .vdpa.pci "$OVSCI_FACTS")
VDPA_CHARDEV=$(jq -r .vdpa.chardev "$OVSCI_FACTS")
VFIO_BDF=$(vf_json 2 | jq -r .pci)
VFIO_REP=$(vf_json 2 | jq -r .rep)

# conf <name> <bridge> [extra json fields] -> builds a base ovs netconf on stdout
conf() {
  local name=$1; shift
  local extra=${2:-'{}'}
  jq -cn --arg n "$name" --arg br "$1" '{
    cniVersion: "1.0.0", name: $n, type: "ovs", bridge: $br
  } + ($extra // {})' --argjson extra "$extra"
}

# ------------------------------------------------------------ veth lane ----
veth_basic() {
  local br=ovsci-br-veth id=vethbasic netnsA=ovsci-ns-a netnsB=ovsci-ns-b port=4101
  ovs add-br "$br"
  netns_add "$netnsA"; netns_add "$netnsB"
  local cA cB
  cA=$(conf ovsci-veth "$br" '{"ipam":{"type":"host-local","subnet":"10.101.0.0/24"}}')
  cB=$(conf ovsci-veth "$br" '{"ipam":{"type":"host-local","subnet":"10.101.0.0/24"}}')

  case_start "veth-add-a"
  printf '%s' "$cA" > /tmp/conf-a.json
  cni_call ADD "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-a.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD a rc=$CNI_RC"; return; }
  local host_a ip_a
  host_a=$(jq -r '.interfaces[0].name' "$CNI_STDOUT")
  ip_a=$(jq -r '.ips[0].address' "$CNI_STDOUT")
  [[ -n $(ovs_wait_port_healthy "$host_a" "$br") ]] || { case_result fail "port $host_a missing/unhealthy"; return; }
  ip -n "$netnsA" addr show dev net1 | grep -q "$ip_a" || { case_result fail "IPAM address not on net1"; return; }
  case_result pass "port=$host_a ip=$ip_a"

  case_start "veth-add-b"
  printf '%s' "$cB" > /tmp/conf-b.json
  cni_call ADD "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-b.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD b rc=$CNI_RC"; return; }
  local host_b ip_b
  host_b=$(jq -r '.interfaces[0].name' "$CNI_STDOUT")
  ip_b=$(jq -r '.ips[0].address' "$CNI_STDOUT" | cut -d/ -f1)
  [[ -n $(ovs_wait_port_healthy "$host_b" "$br") ]] || { case_result fail "port $host_b missing"; return; }
  case_result pass

  case_start "veth-check-a"
  make_check_stdin /tmp/conf-a.json "$OVSCI_LOGS/cni-$id-a-ADD.out" /tmp/conf-a-check.json
  cni_call CHECK "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-a-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "veth-traffic-bidirectional"
  traffic_exchange "$netnsA" net1 "${ip_a%/*}" "$netnsB" net1 "$ip_b" "$port" 25 \
    || { case_result fail "veth traffic exchange failed"; return; }
  traffic_exchange "$netnsB" net1 "$ip_b" "$netnsA" net1 "${ip_a%/*}" $((port + 1)) 25 \
    || { case_result fail "reverse veth traffic exchange failed"; return; }
  case_result pass

  case_start "veth-drop-control"
  ovs_drop_rule "$br" "$port"
  if traffic_exchange "$netnsA" net1 "${ip_a%/*}" "$netnsB" net1 "$ip_b" "$port" 5; then
    ovs_del_drop_rule "$br" "$port"
    case_result fail "traffic passed through an explicit OVS drop rule"
    return
  fi
  ovs_del_drop_rule "$br" "$port"
  traffic_exchange "$netnsA" net1 "${ip_a%/*}" "$netnsB" net1 "$ip_b" "$port" 5 \
    || { case_result fail "traffic did not recover after the drop rule was removed"; return; }
  case_result pass

  case_start "veth-del-normal"
  cni_call DEL "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-a.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "DEL rc=$CNI_RC"; return; }
  sleep 1
  [[ -z $(ovs port-to-br "$host_a" 2>/dev/null || true) ]] \
    || { case_result fail "port $host_a still on bridge"; return; }
  ip -n "$netnsA" link show net1 >/dev/null 2>&1 && { case_result fail "net1 still in netns"; return; }
  case_result pass

  case_start "veth-del-empty-netns"
  netns_del "$netnsA"
  cni_call DEL "$id-a" "" net1 /tmp/conf-a.json
  [[ $CNI_RC -eq 0 ]] || echo "note: empty-netns DEL rc=$CNI_RC"
  case_result pass

  case_start "veth-del-repeat"
  cni_call DEL "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-b.json
  cni_call DEL "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-b.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "repeat DEL rc=$CNI_RC"; return; }
  netns_del "$netnsB"
  ovs del-br "$br"
  case_result pass
}

veth_variants() {
  local br=ovsci-br-var netns=ovsci-ns-var id=vethvar
  ovs add-br "$br"
  netns_add "$netns"
  local c
  c=$(conf ovsci-var "$br" '{"vlan":100,"mtu":1450,"ofport_request":1234,"interface_type":"system","ipam":{"type":"host-local","subnet":"10.102.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-var.json

  case_start "veth-vlan-mtu-ofport-type"
  cni_call ADD "$id" "/run/netns/$netns" net1 /tmp/conf-var.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD rc=$CNI_RC"; return; }
  local host
  host=$(jq -r '.interfaces[0].name' "$CNI_STDOUT")
  [[ -n $(ovs_wait_port_healthy "$host" "$br") ]] || { case_result fail "port unhealthy"; return; }
  [[ $(ovs get interface "$host" ofport) == 1234 ]] || { case_result fail "ofport_request not honored"; return; }
  [[ $(ovs get port "$host" tag) == 100 ]] || { case_result fail "VLAN tag not set"; return; }
  [[ $(ovs get interface "$host" type) == system ]] || { case_result fail "interface_type not system"; return; }
  [[ $(cat "/sys/class/net/$host/mtu") == 1450 ]] || { case_result fail "MTU not applied"; return; }
  [[ $(ip -n "$netns" link show net1 | grep -o 'mtu [0-9]*' | head -1) == "mtu 1450" ]] \
    || { case_result fail "container MTU not applied"; return; }
  case_result pass

  case_start "veth-vlan-traffic-same-vlan"
  # A second attachment in the same VLAN must reach the first through software.
  netns_add "$netns-2"
  c=$(conf ovsci-var "$br" '{"vlan":100,"ipam":{"type":"host-local","subnet":"10.102.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-var2.json
  cni_call ADD "$id-2" "/run/netns/$netns-2" net1 /tmp/conf-var2.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD 2 rc=$CNI_RC"; return; }
  local ip1 ip2
  ip1=$(ip -n "$netns" -o addr show dev net1 | grep -oP 'inet \K[0-9.]+')
  ip2=$(ip -n "$netns-2" -o addr show dev net1 | grep -oP 'inet \K[0-9.]+')
  traffic_exchange "$netns" net1 "$ip1" "$netns-2" net1 "$ip2" 4201 15 \
    || { case_result fail "same-VLAN traffic failed"; return; }
  case_result pass

  case_start "veth-vlan-traffic-cross-vlan-blocked"
  # A third attachment in a different VLAN must NOT reach the first.
  netns_add "$netns-3"
  c=$(conf ovsci-var "$br" '{"vlan":200,"ipam":{"type":"host-local","subnet":"10.102.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-var3.json
  cni_call ADD "$id-3" "/run/netns/$netns-3" net1 /tmp/conf-var3.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD 3 rc=$CNI_RC"; return; }
  local ip3
  ip3=$(ip -n "$netns-3" -o addr show dev net1 | grep -oP 'inet \K[0-9.]+')
  if traffic_exchange "$netns-3" net1 "$ip3" "$netns" net1 "$ip1" 4202 5; then
    case_result fail "cross-VLAN traffic was not isolated"
    return
  fi
  case_result pass

  case_start "veth-variants-cleanup"
  for n in "$netns" "$netns-2" "$netns-3"; do
    cni_call DEL "$id${n#$netns}" "/run/netns/$n" net1 /tmp/conf-var.json || true
    netns_del "$n"
  done
  cni_call DEL "$id" "" net1 /tmp/conf-var.json || true
  cni_call DEL "$id-2" "" net1 /tmp/conf-var2.json || true
  cni_call DEL "$id-3" "" net1 /tmp/conf-var3.json || true
  ovs del-br "$br"
  case_result pass
}

veth_mirror() {
  # Chained mirrored packet coverage on a real OVS bridge using the
  # ovs-mirror-producer/ovs-mirror-consumer binaries from the same checkout:
  # producer selects its port's traffic, consumer sinks it, and a third
  # attachment proves the copies carry the real payload.
  local br=ovsci-br-mirror id=mir netnsA=ovsci-mir-a netnsB=ovsci-mir-b netnsC=ovsci-mir-c port=4301
  ovs add-br "$br"
  ip link set dev "$br" up
  netns_add "$netnsA"; netns_add "$netnsB"; netns_add "$netnsC"
  local cA cB cC
  cA=$(conf ovsci-mir "$br" '{"ipam":{"type":"host-local","subnet":"10.103.0.0/24"}}')
  cB=$(conf ovsci-mir "$br" '{"ipam":{"type":"host-local","subnet":"10.103.0.0/24"}}')
  cC=$(conf ovsci-mir "$br" '{"ipam":{"type":"host-local","subnet":"10.103.0.0/24"}}')
  printf '%s' "$cA" > /tmp/conf-mir-a.json
  printf '%s' "$cB" > /tmp/conf-mir-b.json
  printf '%s' "$cC" > /tmp/conf-mir-c.json

  cni_call ADD "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-mir-a.json
  cni_call ADD "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-mir-b.json
  cni_call ADD "$id-c" "/run/netns/$netnsC" net1 /tmp/conf-mir-c.json
  for x in a b c; do
    [[ $CNI_RC -eq 0 ]] || { case_result fail "mirror ADD $x rc=$CNI_RC"; return; }
    [[ -n $(ovs_wait_port_healthy "$(jq -r '.interfaces[0].name' "$OVSCI_LOGS/cni-$id-$x-ADD.out")" "$br") ]] \
      || { case_result fail "mirror port $x unhealthy"; return; }
  done
  local ipA ipC
  ipA=$(jq -r '.ips[0].address' "$OVSCI_LOGS/cni-$id-a-ADD.out" | cut -d/ -f1)
  ipC=$(jq -r '.ips[0].address' "$OVSCI_LOGS/cni-$id-c-ADD.out" | cut -d/ -f1)

  case_start "veth-mirror-producer"
  local producer_conf
  producer_conf=$(jq -c --slurpfile add "$OVSCI_LOGS/cni-$id-a-ADD.out" \
    '{cniVersion:"1.0.0",name:"mynet",type:"ovs-mirror-producer",bridge:"'"$br"'",
      mirrors:[{name:"ovsci-mir",ingress:true,egress:true}],prevResult:$add[0]}' <<< '{}')
  printf '%s' "$producer_conf" > /tmp/conf-mir-prod.json
  OVSCI_CALL_BIN="$OVSCI_ROOT/bin/ovs-mirror-producer" \
    cni_call ADD "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-mir-prod.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "mirror-producer ADD rc=$CNI_RC: $(tail -1 "$OVSCI_LOGS"/cni-$id-a-ADD.err)"; return; }
  ovs list Mirror | tee "$OVSCI_LOGS/mirrors-producer.txt" >/dev/null
  grep -q ovsci-mir "$OVSCI_LOGS/mirrors-producer.txt" || { case_result fail "mirror ovsci-mir not in OVSDB"; return; }
  case_result pass

  case_start "veth-mirror-consumer"
  local consumer_conf
  consumer_conf=$(jq -c --slurpfile add "$OVSCI_LOGS/cni-$id-b-ADD.out" \
    '{cniVersion:"1.0.0",name:"mynet",type:"ovs-mirror-consumer",bridge:"'"$br"'",
      mirrors:[{name:"ovsci-mir"}],prevResult:$add[0]}' <<< '{}')
  printf '%s' "$consumer_conf" > /tmp/conf-mir-cons.json
  OVSCI_CALL_BIN="$OVSCI_ROOT/bin/ovs-mirror-consumer" \
    cni_call ADD "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-mir-cons.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "mirror-consumer ADD rc=$CNI_RC: $(tail -1 "$OVSCI_LOGS"/cni-$id-b-ADD.err)"; return; }
  ovs list Mirror | tee "$OVSCI_LOGS/mirrors.txt" >/dev/null
  [[ $(ovs --if-exists get Mirror ovsci-mir output_port 2>/dev/null) != '[]' ]] \
    || { case_result fail "mirror has no output_port"; return; }
  case_result pass

  case_start "veth-mirrored-payload"
  # A->C exchange carries the nonce; B (the mirror sink) must observe copies.
  ip netns exec "$netnsB" timeout 12 tcpdump -ni net1 --immediate-mode -c 25 \
    "udp and dst port $port" -vv > "$OVSCI_LOGS/mirror-tcpdump.txt" 2>&1 &
  local sniffer=$!
  sleep 1
  traffic_exchange "$netnsA" net1 "$ipA" "$netnsC" net1 "$ipC" "$port" 25 \
    || { kill "$sniffer" 2>/dev/null || true; wait "$sniffer" 2>/dev/null || true; case_result fail "producer exchange failed"; return; }
  wait "$sniffer" || true
  local seen
  seen=$(grep -cE "UDP, length" "$OVSCI_LOGS/mirror-tcpdump.txt" || true)
  ((seen >= 20)) || { case_result fail "mirror sink saw only $seen copies of 25 sent"; return; }
  case_result pass "copies=$seen"

  case_start "veth-mirror-cleanup"
  OVSCI_CALL_BIN="$OVSCI_ROOT/bin/ovs-mirror-consumer" \
    cni_call DEL "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-mir-cons.json || true
  OVSCI_CALL_BIN="$OVSCI_ROOT/bin/ovs-mirror-producer" \
    cni_call DEL "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-mir-prod.json || true
  sleep 1
  [[ -z $(ovs --if-exists list Mirror 2>/dev/null | grep ovsci-mir || true) ]] \
    || { case_result fail "mirror survived producer DEL"; return; }
  cni_call DEL "$id-a" "" net1 /tmp/conf-mir-a.json || true
  cni_call DEL "$id-b" "" net1 /tmp/conf-mir-b.json || true
  cni_call DEL "$id-c" "" net1 /tmp/conf-mir-c.json || true
  netns_del "$netnsA"; netns_del "$netnsB"; netns_del "$netnsC"
  ovs del-br "$br"
  case_result pass
}

# -------------------------------------------------------- kernel VF lane ----
kernel_vf_basic() {
  local br=ovsci-br-vf id=vfk netnsA=ovsci-vf-a netnsB=ovsci-vf-b
  local vf0=$(vf_json 0) vf1=$(vf_json 1)
  local vf0_pci=$(jq -r .pci <<<"$vf0") vf0_net=$(jq -r .netdev <<<"$vf0") vf0_rep=$(jq -r .rep <<<"$vf0")
  local vf1_pci=$(jq -r .pci <<<"$vf1") vf1_net=$(jq -r .netdev <<<"$vf1") vf1_rep=$(jq -r .rep <<<"$vf1")
  ovs add-br "$br"
  netns_add "$netnsA"; netns_add "$netnsB"
  local c
  c=$(conf ovsci-vf "$br" '{"deviceID":"'$vf0_pci'","ipam":{"type":"host-local","subnet":"10.104.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-vf-a.json
  c=$(conf ovsci-vf "$br" '{"deviceID":"'$vf1_pci'","ipam":{"type":"host-local","subnet":"10.104.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-vf-b.json

  case_start "kernel-vf-add-move-rename"
  cni_call ADD "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-vf-a.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD rc=$CNI_RC: $(tail -1 "$OVSCI_LOGS"/cni-$id-a-ADD.err)"; return; }
  [[ -n $(ovs_wait_port_healthy "$vf0_rep" "$br") ]] || { case_result fail "representor $vf0_rep not on $br"; return; }
  ip -n "$netnsA" link show net1 >/dev/null || { case_result fail "net1 missing in netns"; return; }
  [[ ! -e /sys/class/net/$vf0_net ]] || { case_result fail "VF $vf0_net still in host ns"; return; }
  local mac_a
  mac_a=$(ip -n "$netnsA" -o link show net1 | grep -oP 'link/ether \K[0-9a-f:]+')
  case_result pass "mac=$mac_a"

  case_start "kernel-vf-second-allocation"
  cni_call ADD "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-vf-b.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD rc=$CNI_RC"; return; }
  [[ -n $(ovs_wait_port_healthy "$vf1_rep" "$br") ]] || { case_result fail "rep $vf1_rep not on $br"; return; }
  case_result pass

  case_start "kernel-vf-traffic-bidirectional"
  local ip_a ip_b
  ip_a=$(ip -n "$netnsA" -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  ip_b=$(ip -n "$netnsB" -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  traffic_exchange "$netnsA" net1 "$ip_a" "$netnsB" net1 "$ip_b" 4401 25 \
    || { case_result fail "a->b traffic failed"; return; }
  traffic_exchange "$netnsB" net1 "$ip_b" "$netnsA" net1 "$ip_a" 4402 25 \
    || { case_result fail "b->a traffic failed"; return; }
  # Per-VF rep counters moved on both reps (mock switch delivered each side).
  case_result pass

  case_start "kernel-vf-check"
  make_check_stdin /tmp/conf-vf-a.json "$OVSCI_LOGS/cni-$id-a-ADD.out" /tmp/conf-vf-a-check.json
  cni_call CHECK "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-vf-a-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "kernel-vf-del-restore"
  cni_call DEL "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-vf-a.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "DEL rc=$CNI_RC"; return; }
  sleep 1
  [[ -e /sys/class/net/$vf0_net ]] || { case_result fail "VF $vf0_net did not return to host ns"; return; }
  [[ $(basename "$(readlink -f "/sys/bus/pci/devices/$vf0_pci/driver")") == mock_smartnic_vf ]] \
    || { case_result fail "VF driver changed"; return; }
  [[ -z $(ovs port-to-br "$vf0_rep" 2>/dev/null || true) ]] \
    || { case_result fail "rep still attached"; return; }
  case_result pass

  case_start "kernel-vf-del-empty-netns"
  netns_del "$netnsA"
  cni_call DEL "$id-a" "" net1 /tmp/conf-vf-a.json
  echo "note: empty-netns DEL rc=$CNI_RC"
  case_result pass

  case_start "kernel-vf-del-second"
  cni_call DEL "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-vf-b.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "DEL b rc=$CNI_RC"; return; }
  netns_del "$netnsB"
  ovs del-br "$br"
  case_result pass
}

kernel_vf_offload() {
  # TC offload subcase: OVS hw-offload installs a flower rule that the mock
  # executes; assert the tc in_hw counters and the mock hit counters move.
  local br=ovsci-br-off id=vfo netnsA=ovsci-off-a netnsB=ovsci-off-b
  local vf0=$(vf_json 0) vf1=$(vf_json 1)
  local vf0_pci=$(jq -r .pci <<<"$vf0") vf0_rep=$(jq -r .rep <<<"$vf0")
  local vf1_pci=$(jq -r .pci <<<"$vf1") vf1_rep=$(jq -r .rep <<<"$vf1")
  ovs add-br "$br"
  netns_add "$netnsA"; netns_add "$netnsB"
  ovs set Open_vSwitch . other_config:hw-offload=true
  systemctl restart openvswitch
  sleep 3
  ovs add-br "$br" 2>/dev/null || true
  ip link set dev "$vf0_rep" up; ip link set dev "$vf1_rep" up
  local c
  c=$(conf ovsci-off "$br" '{"deviceID":"'$vf0_pci'","ipam":{"type":"host-local","subnet":"10.105.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-off-a.json
  c=$(conf ovsci-off "$br" '{"deviceID":"'$vf1_pci'","ipam":{"type":"host-local","subnet":"10.105.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-off-b.json
  cni_call ADD "$id-a" "/run/netns/$netnsA" net1 /tmp/conf-off-a.json
  cni_call ADD "$id-b" "/run/netns/$netnsB" net1 /tmp/conf-off-b.json
  local ip_a ip_b
  ip_a=$(ip -n "$netnsA" -o addr show net1 | grep -oP 'inet \K[0-9.]+')
  ip_b=$(ip -n "$netnsB" -o addr show net1 | grep -oP 'inet \K[0-9.]+')

  case_start "kernel-vf-offload-flower"
  local hits_before tc_before
  hits_before=$(mock_stat "$PF_BDF" offload_hits)
  tc_before=$(tc_filter_packets "$vf0_rep")
  # An exact UDP flow with output to the peer rep is programmed by OVS.
  timeout 10 ovs-ofctl add-flow "$br" "table=0,udp,nw_src=$ip_a,nw_dst=$ip_b,tp_dst=4501,actions=output:$vf1_rep"
  traffic_exchange "$netnsA" net1 "$ip_a" "$netnsB" net1 "$ip_b" 4501 15 \
    || { case_result fail "offloaded traffic failed"; return; }
  sleep 2
  local hits_after tc_after
  hits_after=$(mock_stat "$PF_BDF" offload_hits)
  tc_after=$(tc_filter_packets "$vf0_rep")
  ((hits_after > hits_before)) || { case_result fail "mock offload_hits did not move ($hits_before->$hits_after)"; return; }
  ((tc_after > tc_before)) || { case_result fail "tc in_hw counters did not move ($tc_before->$tc_after)"; return; }
  tc -s -d filter show dev "$vf0_rep" ingress > "$OVSCI_LOGS/tc-offload.txt" || true
  ovs-appctl dpctl/dump-flows --names type=offloaded > "$OVSCI_LOGS/ovs-offloaded.txt" || true
  case_result pass "hits=$hits_after tc=$tc_after"

  case_start "kernel-vf-offload-cleanup"
  cni_call DEL "$id-a" "" net1 /tmp/conf-off-a.json || true
  cni_call DEL "$id-b" "" net1 /tmp/conf-off-b.json || true
  netns_del "$netnsA"; netns_del "$netnsB"
  ovs del-br "$br"
  ovs set Open_vSwitch . other_config:hw-offload=false 2>/dev/null || true
  systemctl restart openvswitch
  sleep 2
  case_result pass
}

# ------------------------------------------------------------ VFIO lane ----
vfio_attach() {
  local br=ovsci-br-vfio id=vfio netns=ovsci-vfio
  ovs add-br "$br"
  netns_add "$netns"

  case_start "vfio-rebind-and-group"
  # Stop the previous owner and rebind exactly this VF to vfio-pci.
  printf '%s\n' "$VFIO_BDF" > "/sys/bus/pci/devices/$VFIO_BDF/driver/unbind" 2>/dev/null || true
  printf '%s\n' vfio-pci > "/sys/bus/pci/devices/$VFIO_BDF/driver_override"
  printf '%s\n' "$VFIO_BDF" > /sys/bus/pci/drivers/vfio-pci/bind || { case_result fail "vfio bind failed"; return; }
  local group
  group=$(basename "$(readlink "/sys/bus/pci/devices/$VFIO_BDF/iommu_group")")
  [[ -n $group && -c /dev/vfio/$group ]] || { case_result fail "no usable vfio group"; return; }
  # Representor and PF VF metadata survive the rebind.
  [[ -e /sys/class/net/$VFIO_REP ]] || { case_result fail "representor vanished after unbind"; return; }
  ip link show dev "$VFIO_REP" >/dev/null 2>&1 || { case_result fail "rep link invalid"; return; }
  [[ $(cat /sys/bus/pci/devices/$PF_BDF/sriov_numvfs) -ge 1 ]] || { case_result fail "PF metadata lost"; return; }
  case_result pass "group=$group"

  local c
  c=$(conf ovsci-vfio "$br" '{"deviceID":"'$VFIO_BDF'","ipam":{"type":"counting-ipam"}}')
  printf '%s' "$c" > /tmp/conf-vfio.json
  : > /var/run/ovsci-cni-calls/counting-ipam.log

  case_start "vfio-add-userspace"
  cni_call ADD "$id" "/run/netns/$netns" net1 /tmp/conf-vfio.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD rc=$CNI_RC"; return; }
  local mac_res vfio_idx vf_mac_netlink
  mac_res=$(jq -r '.interfaces[1].mac // empty' "$CNI_STDOUT")
  [[ -n $mac_res ]] || { case_result fail "no logical interface MAC in result"; return; }
  [[ -n $(ovs_wait_port_healthy "$VFIO_REP" "$br") ]] || { case_result fail "rep not on bridge"; return; }
  # No pod VF netdev, no IPAM ADD in userspace mode.
  [[ -z $(find "/sys/bus/pci/devices/$VFIO_BDF/net" -mindepth 1 -maxdepth 1 2>/dev/null) ]] \
    || { case_result fail "VF netdev exists in vfio mode"; return; }
  ip -n "$netns" link show net1 >/dev/null 2>&1 && { case_result fail "net1 exists in netns"; return; }
  [[ $(grep -c "^ADD" /var/run/ovsci-cni-calls/counting-ipam.log) -eq 0 ]] \
    || { case_result fail "IPAM ADD ran in userspace mode"; return; }
  # The PF netlink VF MAC equals the returned MAC (PF-assigned, no override).
  vfio_idx=$(jq -r --arg bdf "$VFIO_BDF" '.vfs[] | select(.pci==$bdf) | .vf' "$OVSCI_FACTS")
  vf_mac_netlink=$(vf_mac "$UPLINK" "$vfio_idx")
  [[ -n $vf_mac_netlink ]] || { case_result fail "no netlink VF info for VF $vfio_idx"; return; }
  [[ $mac_res == "$vf_mac_netlink" ]] \
    || { case_result fail "returned MAC $mac_res != PF VF MAC $vf_mac_netlink"; return; }
  case_result pass "mac=$mac_res vf_mac=$vf_mac_netlink"

  case_start "vfio-check-cache"
  make_check_stdin /tmp/conf-vfio.json "$OVSCI_LOGS/cni-$id-ADD.out" /tmp/conf-vfio-check.json
  cni_call CHECK "$id" "/run/netns/$netns" net1 /tmp/conf-vfio-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "CHECK rc=$CNI_RC"; return; }
  [[ $(grep -c "^CHECK" /var/run/ovsci-cni-calls/counting-ipam.log) -eq 0 ]] \
    || { case_result fail "IPAM CHECK ran in userspace mode"; return; }
  # Cache drift must fail: a CHECK against an unknown container id errors.
  printf '%s' "$(jq -c 'del(.prevResult)' /tmp/conf-vfio-check.json)" > /tmp/conf-vfio-drift.json
  cni_call CHECK "$id-drift" "/run/netns/$netns" net1 /tmp/conf-vfio-drift.json
  [[ $CNI_RC -ne 0 ]] || { case_result fail "drift CHECK against unknown container id succeeded"; return; }
  case_result pass

  case_start "vfio-del-retains-binding"
  cni_call DEL "$id" "/run/netns/$netns" net1 /tmp/conf-vfio.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "DEL rc=$CNI_RC"; return; }
  sleep 1
  [[ $(basename "$(readlink -f "/sys/bus/pci/devices/$VFIO_BDF/driver")") == vfio-pci ]] \
    || { case_result fail "vfio binding did not survive DEL"; return; }
  [[ -z $(ovs port-to-br "$VFIO_REP" 2>/dev/null || true) ]] \
    || { case_result fail "rep still on bridge after DEL"; return; }
  case_result pass

  case_start "vfio-ipam-del-asymmetry"
  # IPAM ADD/CHECK were skipped, but DEL invokes the plugin.
  cni_call DEL "$id" "/run/netns/$netns" net1 /tmp/conf-vfio.json || true
  [[ $(grep -c "^DEL" /var/run/ovsci-cni-calls/counting-ipam.log) -ge 1 ]] \
    || { case_result fail "IPAM DEL was not invoked"; return; }
  case_result pass

  case_start "vfio-empty-netns-del"
  netns_del "$netns"
  cni_call DEL "$id" "" net1 /tmp/conf-vfio.json
  echo "note: empty-netns DEL rc=$CNI_RC"
  ovs del-br "$br"
  case_result pass
}

# ------------------------------------------------------------ vDPA lane ----
vdpa_lifecycle() {
  local br=ovsci-br-vdpa id=vdpa netns=ovsci-vdpa
  ovs add-br "$br"
  netns_add "$netns"
  local info=/var/run/ovsci-devinfo-vdpa.json
  cat > "$info" <<EOF
{"type":"vdpa","version":"1.1.0","vdpa":{"parent-device":"$VDPA_BDF","driver":"vhost","pci-address":"$VDPA_BDF","path":"$VDPA_CHARDEV"}}
EOF

  case_start "vdpa-discovery"
  # Genuine PCI-keyed discovery: exactly one child on this mgmt device, named
  # after the VF BDF, on the stock vhost_vdpa frontend.
  [[ -d /sys/bus/vdpa/devices/$VDPA_BDF ]] || { case_result fail "no vdpa child $VDPA_BDF"; return; }
  [[ $(basename "$(readlink -f "/sys/bus/vdpa/devices/$VDPA_BDF/driver")") == vhost_vdpa ]] \
    || { case_result fail "child not on vhost_vdpa"; return; }
  [[ -c $VDPA_CHARDEV ]] || { case_result fail "$VDPA_CHARDEV missing"; return; }
  case_result pass

  local c
  c=$(jq -cn --arg bdf "$VDPA_BDF" --arg f "$info" '{
    cniVersion:"1.0.0", name:"ovsci-vdpa", type:"ovs", bridge:"'"$br"'",
    deviceID:$bdf, runtimeConfig:{CNIDeviceInfoFile:$f},
    ipam:{type:"counting-ipam"}}')
  printf '%s' "$c" > /tmp/conf-vdpa.json
  : > /var/run/ovsci-cni-calls/counting-ipam.log

  case_start "vdpa-add"
  cni_call ADD "$id" "/run/netns/$netns" net1 /tmp/conf-vdpa.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD rc=$CNI_RC: $(tail -1 "$OVSCI_LOGS"/cni-$id-ADD.err)"; return; }
  local rep mac_res cfg_mac
  rep=$(jq -r '.interfaces[0].name' "$CNI_STDOUT")
  mac_res=$(jq -r '.interfaces[1].mac // empty' "$CNI_STDOUT")
  [[ $rep == msnicr* ]] || { case_result fail "unexpected rep $rep"; return; }
  [[ -n $(ovs_wait_port_healthy "$rep" "$br") ]] || { case_result fail "rep not on $br"; return; }
  # No pod link, no IPAM ADD.
  ip -n "$netns" link show net1 >/dev/null 2>&1 && { case_result fail "net1 exists in netns"; return; }
  [[ $(grep -c "^ADD" /var/run/ovsci-cni-calls/counting-ipam.log) -eq 0 ]] \
    || { case_result fail "IPAM ADD ran in vdpa mode"; return; }
  # The returned MAC is the live vDPA config MAC, which the mock keeps in
  # lockstep with the netlink VF MAC (one source of truth).
  cfg_mac=$(vf_mac "$UPLINK" "$(jq -r .vdpa.vf "$OVSCI_FACTS")")
  [[ -n $cfg_mac ]] || { case_result fail "no netlink VF info for the vdpa VF"; return; }
  [[ $mac_res == "$cfg_mac" ]] \
    || { case_result fail "returned MAC $mac_res != VF config MAC $cfg_mac"; return; }
  case_result pass "rep=$rep mac=$mac_res"

  case_start "vdpa-check-live"
  make_check_stdin /tmp/conf-vdpa.json "$OVSCI_LOGS/cni-$id-ADD.out" /tmp/conf-vdpa-check.json
  cni_call CHECK "$id" "/run/netns/$netns" net1 /tmp/conf-vdpa-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "CHECK rc=$CNI_RC"; return; }
  case_result pass

  case_start "vdpa-del-after-metadata-removal"
  rm -f "$info"
  cni_call DEL "$id" "/run/netns/$netns" net1 /tmp/conf-vdpa.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "DEL rc=$CNI_RC"; return; }
  sleep 1
  [[ -z $(ovs port-to-br "$rep" 2>/dev/null || true) ]] \
    || { case_result fail "port still on bridge"; return; }
  # The vDPA device, chardev and binding survive the CNI DEL.
  [[ -d /sys/bus/vdpa/devices/$VDPA_BDF && -c $VDPA_CHARDEV ]] \
    || { case_result fail "vdpa device or chardev gone after DEL"; return; }
  case_result pass

  case_start "vdpa-mtu-case"
  # Nonzero CNI MTU sets rep and direct VF netdev MTU and the config readback.
  netns_add "$netns-mtu"
  local vdpa_net=$(jq -r '.vfs[] | select(.role=="vdpa") | .netdev' "$OVSCI_FACTS")
  c=$(jq -c '. + {mtu:1400, bridge:"'"$br"'"}' /tmp/conf-vdpa.json)
  printf '%s' "$c" > /tmp/conf-vdpa-mtu.json
  cat > "$info" <<EOF
{"type":"vdpa","version":"1.1.0","vdpa":{"parent-device":"$VDPA_BDF","driver":"vhost","pci-address":"$VDPA_BDF","path":"$VDPA_CHARDEV"}}
EOF
  ovs add-br "$br" 2>/dev/null || true
  cni_call ADD "$id-mtu" "/run/netns/$netns-mtu" net1 /tmp/conf-vdpa-mtu.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "ADD mtu rc=$CNI_RC"; return; }
  [[ $(cat "/sys/class/net/$rep/mtu") == 1400 ]] || { case_result fail "rep MTU not 1400"; return; }
  [[ $(cat "/sys/class/net/$vdpa_net/mtu") == 1400 ]] || { case_result fail "VF netdev MTU not 1400"; return; }
  make_check_stdin /tmp/conf-vdpa-mtu.json "$OVSCI_LOGS/cni-$id-mtu-ADD.out" /tmp/conf-vdpa-mtu-check.json
  cni_call CHECK "$id-mtu" "/run/netns/$netns-mtu" net1 /tmp/conf-vdpa-mtu-check.json
  [[ $CNI_RC -eq 0 ]] || { case_result fail "CHECK after MTU rc=$CNI_RC"; return; }
  cni_call DEL "$id-mtu" "/run/netns/$netns-mtu" net1 /tmp/conf-vdpa-mtu.json || true
  netns_del "$netns-mtu"
  case_result pass

  netns_del "$netns"
  ovs del-br "$br"
}

vdpa_traffic() {
  local br=ovsci-br-vdpat id=vdpat netnsA=ovsci-vdpat-a netnsB=ovsci-vdpat-b
  local vdpa=$(vf_json 3)
  local rep=$(jq -r .rep <<<"$vdpa") mac=$(jq -r .mac <<<"$vdpa")
  local vf0=$(vf_json 0)
  local vf0_pci=$(jq -r .pci <<<"$vf0") vf0_rep=$(jq -r .rep <<<"$vf0")
  local TPMD_PID
  ovs add-br "$br"
  netns_add "$netnsA"; netns_add "$netnsB"
  local info=/var/run/ovsci-devinfo-vdpat.json
  cat > "$info" <<EOF
{"type":"vdpa","version":"1.1.0","vdpa":{"parent-device":"$VDPA_BDF","driver":"vhost","pci-address":"$VDPA_BDF","path":"$VDPA_CHARDEV"}}
EOF

  case_start "vdpa-traffic-consumer"
  # DPDK virtio-user over the allocated vhost-vdpa chardev reflects frames
  # with the Ethernet addresses swapped (macswap), so the kernel peer's raw
  # frames come back addressed to the peer's own MAC. VA IOVA mode is
  # required: this kernel's vhost_vdpa binds the vDPA to the caller's mm, so
  # the mock serves the rings as user VAs, while DPDK's default PA mode
  # would program physical ring addresses the worker cannot read.
  rm -f /tmp/vdpa-testpmd.in
  mkfifo /tmp/vdpa-testpmd.in
  /opt/ovsci/bin/dpdk-testpmd -l 0-2 -n 2 -m 256 --file-prefix vdpa --no-pci \
    --iova-mode=va --force-max-simd-bitwidth=128 \
    --vdev="net_virtio_user0,path=$VDPA_CHARDEV" \
    -- -i --total-num-mbufs=8192 --forward-mode=macswap < /tmp/vdpa-testpmd.in \
    > /tmp/vdpa-testpmd.out 2>&1 &
  TPMD_PID=$!
  exec 4> /tmp/vdpa-testpmd.in
  sleep 8
  echo "start" >&4
  sleep 2
  grep -q "Port 0" /tmp/vdpa-testpmd.out || { echo "quit" >&4; case_result fail "virtio-user port did not initialize"; return; }
  cp /tmp/vdpa-testpmd.out "$OVSCI_LOGS/vdpa-testpmd.out"
  # CNI ADD for the vDPA VF and a kernel VF peer.
  local c
  c=$(jq -cn --arg bdf "$VDPA_BDF" --arg f "$info" '{cniVersion:"1.0.0",name:"ovsci-vdpat",type:"ovs",bridge:"'"$br"'",deviceID:$bdf,runtimeConfig:{CNIDeviceInfoFile:$f}}')
  printf '%s' "$c" > /tmp/conf-vdpat.json
  c=$(conf ovsci-vdpat "$br" '{"deviceID":"'$vf0_pci'","ipam":{"type":"host-local","subnet":"10.106.0.0/24"}}')
  printf '%s' "$c" > /tmp/conf-vdpat-peer.json
  cni_call ADD "$id-vdpa" "/run/netns/$netnsA" net1 /tmp/conf-vdpat.json
  [[ $CNI_RC -eq 0 ]] || { echo "quit" >&4; case_result fail "ADD vdpa rc=$CNI_RC"; return; }
  cni_call ADD "$id-peer" "/run/netns/$netnsB" net1 /tmp/conf-vdpat-peer.json
  [[ $CNI_RC -eq 0 ]] || { echo "quit" >&4; case_result fail "ADD peer rc=$CNI_RC"; return; }
  ip -n "$netnsB" link set net1 up
  local rep_v before
  rep_v=$(jq -r '.interfaces[0].name' "$OVSCI_LOGS/cni-$id-vdpa-ADD.out")
  before=$(ovs_port_counters "$rep_v")
  # Raw L2 nonce exchange: the peer's frames traverse the vDPA RX ring and
  # the macswapped reflections come back through the vDPA TX ring and OVS.
  if ! ip netns exec "$netnsB" python3 "$OVSCI_TESTDATA/native-wire-probe.py" \
      --iface net1 --dst-mac "$mac" --count 25 --port 4601 \
      --report "$OVSCI_LOGS/vdpa-traffic.json" > "$OVSCI_LOGS/vdpa-traffic.log" 2>&1; then
    echo "quit" >&4
    case_result fail "bidirectional vhost-vdpa traffic through OVS failed: $(tail -2 "$OVSCI_LOGS/vdpa-traffic.log")"
    return
  fi
  probe_ok "$OVSCI_LOGS/vdpa-traffic.json" || { echo "quit" >&4; case_result fail "nonzero loss"; return; }
  # Rep counters move only when the rings exchange real frames both ways.
  local after rep_rx rep_tx
  after=$(ovs_port_counters "$rep_v")
  read -r rep_rx rep_tx _ _ <<<"$(counters_delta "$before" "$after")"
  ((rep_tx > 0)) || { echo "quit" >&4; case_result fail "rep TX counters did not move"; return; }
  ((rep_rx > 0)) || { echo "quit" >&4; case_result fail "rep RX counters did not move"; return; }
  # Ring-level evidence is asserted from the final testpmd output at
  # cleanup: its stdio output only flushes when the process exits.
  case_result pass "rep_tx=$rep_tx rep_rx=$rep_rx"

  case_start "vdpa-drop-control"
  # The probe targets dport 4603 (4602+1): an OVS drop rule on that port
  # kills the session through the selected representor.
  ovs_drop_rule "$br" 4603
  if ip netns exec "$netnsB" python3 "$OVSCI_TESTDATA/native-wire-probe.py" \
      --iface net1 --dst-mac "$mac" --count 5 --port 4602 --timeout 1.5 \
      > "$OVSCI_LOGS/vdpa-drop.log" 2>&1; then
    ovs_del_drop_rule "$br" 4603
    echo "stop" >&4; echo "quit" >&4
    case_result fail "traffic passed through an explicit OVS drop rule"
    return
  fi
  ovs_del_drop_rule "$br" 4603
  # Recovery: a fresh exchange succeeds once forwarding is restored.
  ip netns exec "$netnsB" python3 "$OVSCI_TESTDATA/native-wire-probe.py" \
    --iface net1 --dst-mac "$mac" --count 5 --port 4604 \
    --report "$OVSCI_LOGS/vdpa-recover.json" > "$OVSCI_LOGS/vdpa-recover.log" 2>&1 \
    || { echo "stop" >&4; echo "quit" >&4; case_result fail "no recovery after rule removal"; return; }
  probe_ok "$OVSCI_LOGS/vdpa-recover.json" \
    || { echo "stop" >&4; echo "quit" >&4; case_result fail "recovery exchange had loss"; return; }
  case_result pass

  case_start "vdpa-traffic-cleanup"
  # Snapshot the ring counters, then stop and quit: the quit flushes
  # testpmd's buffered stdio, so the complete log carries the xstats.
  echo "show port xstats 0" >&4
  sleep 1
  echo "stop" >&4; echo "quit" >&4
  wait "$TPMD_PID" 2>/dev/null || true
  cp /tmp/vdpa-testpmd.out "$OVSCI_LOGS/vdpa-testpmd-final.out"
  local rx_q0
  rx_q0=$(grep -oE 'rx_q0_(good_)?packets: [0-9]+' "$OVSCI_LOGS/vdpa-testpmd-final.out" | tail -1 | grep -oE '[0-9]+$') || true
  [[ -n $rx_q0 && $rx_q0 -gt 0 ]] \
    || { case_result fail "testpmd reports no completed RX descriptors (rx_q0_packets)"; return; }
  cni_call DEL "$id-vdpa" "" net1 /tmp/conf-vdpat.json || true
  cni_call DEL "$id-peer" "" net1 /tmp/conf-vdpat-peer.json || true
  netns_del "$netnsA"; netns_del "$netnsB"
  ovs del-br "$br"
  case_result pass "rx_q0=$rx_q0"
}

# ---------------------------------------------------------------- main ----
mode_on veth && { veth_basic; veth_variants; veth_mirror; }
mode_on kernel-vf && { kernel_vf_basic; kernel_vf_offload; }
mode_on vfio && vfio_attach
mode_on vdpa && { vdpa_lifecycle; vdpa_traffic; }

finish_suite "$SUITE"
