#!/usr/bin/env bash
# Native QEMU igb VF queue proof (VFIO Stage 1, OVS-independent).
#
# Runs in the guest while the dedicated PF is still on the native igb driver:
# creates one VF, rebinds it to vfio-pci, drives it with DPDK's stock 82576
# VF PMD through the real emulated rings, and proves bidirectional untagged
# payload between the DPDK consumer and the PF TAP via the sidecar NIC on the
# two-port bridge. This gate must pass before any mock VFIO packet claim.
set -Eeuo pipefail
OVSCI_ROOT=/opt/ovsci
source /opt/ovsci-tests/lib/common.sh
SUITE=native-igb

fail_case() { case_result fail "$1"; finish_suite "$SUITE"; exit 1; }

case_start "native-igb-attest"
mapfile -t pfs < <(lspci -Dmm -d 8086:10c9 | awk '{print $1}')
((${#pfs[@]} == 1)) || fail_case "expected exactly one igb PF, got ${pfs[*]}"
PF_BDF=${pfs[0]}
P=/sys/bus/pci/devices/$PF_BDF
[[ $(basename "$(readlink -f "$P/driver")") == igb ]] || fail_case "PF is not on native igb"
[[ $(cat "$P/sriov_numvfs") == 0 ]] || fail_case "PF must start with zero VFs"
(( $(cat "$P/sriov_totalvfs") >= 1 )) || fail_case "no SR-IOV capability"
DEFAULT_IF=$(ip -o route get 192.168.120.1 | grep -oP 'dev \K[^ ]+' | head -1)
SIDECAR=""
for d in /sys/class/net/*; do
  n=$(basename "$d"); [[ $n == "$DEFAULT_IF" || $n == lo ]] && continue
  [[ $(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null) == virtio_net ]] || continue
  SIDECAR=$n
done
[[ -n $SIDECAR ]] || fail_case "sidecar NIC not found"
ip link set dev "$SIDECAR" up
# QEMU's global RX gate needs STATUS.LU and RCTL.EN, which the kernel igb
# driver only sets once the PF netdev is administratively up: without this
# the PF accepts no frames and routes nothing to the VF pools.
PF_NET=$(find "$P/net" -mindepth 1 -maxdepth 1 -printf '%f\n' | head -1)
[[ -n $PF_NET ]] || fail_case "PF netdev not found"
ip link set dev "$PF_NET" up
ip -o link show dev "$PF_NET" | tee -a "$OVSCI_LOGS/native-pf-state.txt"
case_result pass

case_start "native-igb-vf-vfio-group"
printf '1\n' > "$P/sriov_drivers_autoprobe"
printf '1\n' > "$P/sriov_numvfs" || fail_case "VF creation failed"
VF=$(readlink -f "$P/virtfn0"); VF_BDF=${VF##*/}
# The igbvf probe (mailbox round trips to the PF) can lag VF creation.
i=0 vfnet=""
while ((i < 30)); do
  # pipefail: a missing net dir makes find fail, so guard the substitution.
  vfnet=$(find "$VF/net" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | head -1) || true
  [[ -n $vfnet ]] && break
  sleep 1; ((i+=1))
done
[[ -n $vfnet ]] || fail_case "VF netdev did not appear (igbvf not bound)"
VF_MAC=$(cat "/sys/class/net/$vfnet/address")
# Unbind the kernel VF driver and bind vfio-pci on a viable IOMMU group.
# The modules guest_prepare loads do not survive the IOMMU-args reboot,
# so this phase must load the vfio stack itself.
modprobe vfio || true; modprobe vfio_iommu_type1 || true; modprobe vfio-pci || true
[[ -d /sys/bus/pci/drivers/vfio-pci ]] || fail_case "vfio-pci driver is not registered"
printf '%s\n' "$VF_BDF" > "$VF/driver/unbind" 2>/dev/null || true
modprobe -r igbvf 2>/dev/null || true
printf '%s\n' vfio-pci > "$VF/driver_override"
printf '%s\n' "$VF_BDF" > /sys/bus/pci/drivers/vfio-pci/bind || fail_case "vfio-pci bind failed"
GROUP=$(basename "$(readlink "/sys/bus/pci/devices/$VF_BDF/iommu_group")")
[[ -n $GROUP ]] || fail_case "no viable IOMMU group for $VF_BDF"
[[ -c /dev/vfio/$GROUP ]] || fail_case "/dev/vfio/$GROUP missing"
# Other devices in the group would make the group unusable.
[[ $(find "/sys/kernel/iommu_groups/$GROUP/devices" -maxdepth 1 -type l | wc -l) -eq 1 ]] \
  || fail_case "IOMMU group $GROUP is not exclusive"
case_result pass "group=$GROUP bdf=$VF_BDF"

case_start "native-igb-dpdk-rings"
# DPDK testpmd drives the real emulated VF rings in macswap (reflect) mode:
# RX frames are retransmitted with the Ethernet addresses swapped, so the
# probe's frames come back addressed to the sidecar MAC. The SIMD cap keeps
# the prebuilt binary off AVX-512 paths: GitHub runners mix Xeon generations
# and a partial-feature CPU crashes DPDK's runtime dispatch with SIGILL.
rm -f /tmp/native-testpmd.in /tmp/native-testpmd.out
mkfifo /tmp/native-testpmd.in
/opt/ovsci/bin/dpdk-testpmd -l 0-3 -n 2 -m 256 --file-prefix native -a "$VF_BDF" \
  --force-max-simd-bitwidth=128 \
  -- -i --total-num-mbufs=8192 --forward-mode=macswap < /tmp/native-testpmd.in > /tmp/native-testpmd.out 2>&1 &
TPMD_PID=$!
exec 3> /tmp/native-testpmd.in
sleep 10
# Capture the init output before anything can fail silently.
cp /tmp/native-testpmd.out "$OVSCI_LOGS/native-testpmd.out"
echo "start" >&3
sleep 3
if ! grep -q "Press enter" /tmp/native-testpmd.out; then
  echo "start" >&3; sleep 3
fi
PORT_MAC=$(grep -oE 'MAC (address)?: ([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' /tmp/native-testpmd.out | grep -oE '([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' | head -1) || true
[[ -z $PORT_MAC ]] && PORT_MAC=$(grep -oE '([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' /tmp/native-testpmd.out | head -1) || true
echo "testpmd port mac: $PORT_MAC (igbvf netdev said: $VF_MAC)"
[[ -n $PORT_MAC ]] || { echo "quit" >&3; fail_case "testpmd did not report a port MAC"; }
grep -qiE "EAL.*error|PMD.*error|Fail" /tmp/native-testpmd.out && echo "note: testpmd errors present" || true
cp /tmp/native-testpmd.out "$OVSCI_LOGS/native-testpmd.out"

case_result pass

case_start "native-igb-payload"
# Send nonce frames to the VF through the PF TAP bridge and require echoes.
if ! python3 "$OVSCI_TESTDATA/native-wire-probe.py" \
    --iface "$SIDECAR" --dst-mac "$PORT_MAC" --count 50 \
    --report "$OVSCI_LOGS/native-wire-report.json" | tee "$OVSCI_LOGS/native-wire.json"; then
  echo "stop" >&3; sleep 1; echo "quit" >&3; sleep 2
  cp /tmp/native-testpmd.out "$OVSCI_LOGS/native-testpmd-after.out"
  fail_case "bidirectional native payload through the PF TAP failed"
fi
probe_ok "$OVSCI_LOGS/native-wire.json" || fail_case "payload loss or mismatch nonzero"
echo "show port xstats 0" >&3
sleep 2
echo "stop" >&3
echo "quit" >&3
wait "$TPMD_PID" 2>/dev/null || true
cp /tmp/native-testpmd.out "$OVSCI_LOGS/native-testpmd-after.out"
RX_PKTS=$(grep -A2 'rx_packets' "$OVSCI_LOGS/native-testpmd-after.out" | head -3 | grep -oE '[0-9]+' | head -1) || true
echo "testpmd rx_packets=$RX_PKTS"
case_result pass "rx_packets=$RX_PKTS"

case_start "native-igb-teardown"
printf '%s\n' "$VF_BDF" > "$VF/driver/unbind"
printf '\n' > "$VF/driver_override"
printf '%s\n' igbvf > "$VF/driver_override"
printf '%s\n' "$VF_BDF" > /sys/bus/pci/drivers/igbvf/bind || true
printf '\n' > "$VF/driver_override"
printf '0\n' > "$P/sriov_numvfs"
[[ $(cat "$P/sriov_numvfs") == 0 ]] || fail_case "VF teardown left VFs"
[[ $(basename "$(readlink -f "$P/driver")") == igb ]] || fail_case "PF driver changed"
case_result pass

finish_suite "$SUITE"
