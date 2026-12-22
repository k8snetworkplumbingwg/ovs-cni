#!/usr/bin/env bash
# In-guest device fixture for the OVS-CNI QEMU suite. Runs as root AFTER the
# native-igb phase (if selected): builds the pinned mock driver against the
# running kernel, binds it to the single dedicated emulated igb PF, creates
# the VF/representor topology, publishes the vDPA endpoint, and writes the
# device facts file the suites consume. Any missing prerequisite fails here.
set -Eeuo pipefail

MOCK_SRC=/opt/ovsci/mock-driver
FACTS=/opt/ovsci/device-facts.json
NUM_VFS=5
VDPA_VF=3
VFIO_VF=2
KERNEL_VFS=(0 1)

fail() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "devices: $*"; }

[[ $EUID -eq 0 ]] || fail "run as root"
[[ -d $MOCK_SRC ]] || fail "$MOCK_SRC missing"
[[ -d /lib/modules/$(uname -r)/build ]] || fail "kernel-devel for the running kernel is missing"
[[ $(make -s -C /lib/modules/$(uname -r)/build kernelrelease) == "$(uname -r)" ]] \
  || fail "kernel build tree does not match the running kernel"
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug \
  || fail "debugfs is required for the mock stats"

case "$(systemd-detect-virt --vm)" in
  qemu|kvm) ;;
  *) fail "not a QEMU/KVM guest" ;;
esac

# ------------------------------------------------------------ find the PF ----
mapfile -t pfs < <(lspci -Dmm -d 8086:10c9 | awk '{print $1}')
((${#pfs[@]} == 1)) || fail "expected exactly one emulated igb PF (8086:10c9), got ${pfs[*]}"
PF_BDF=${pfs[0]}
P=/sys/bus/pci/devices/$PF_BDF
[[ -r $P/sriov_totalvfs ]] || fail "the PF lacks SR-IOV capability"
(( $(cat "$P/sriov_totalvfs") >= NUM_VFS )) || fail "not enough totalvfs"
[[ $(cat "$P/sriov_numvfs") == 0 ]] || fail "the PF must start with zero VFs"
[[ $(basename "$(readlink -f "$P/driver")") == igb ]] || fail "the PF must be on the native igb driver"
info "attested emulated PF $PF_BDF on native igb"

# ------------------------------------------------------- build mock driver ----
jobs=$(getconf _NPROCESSORS_ONLN); ((jobs <= 8)) || jobs=8
make -C /lib/modules/"$(uname -r)"/build M="$MOCK_SRC/driver" clean >/dev/null
make -C /lib/modules/"$(uname -r)"/build M="$MOCK_SRC/driver" -j"$jobs" modules
modinfo -F vermagic "$MOCK_SRC/driver/mock_smartnic.ko" | grep -q "^$(uname -r) " \
  || fail "module vermagic mismatch"

# ------------------------------------------------------------- bind the PF ----
modprobe sch_ingress; modprobe cls_flower; modprobe act_mirred
modprobe vdpa; modprobe vhost_iotlb; modprobe vringh; modprobe vhost_vdpa
modprobe vfio; modprobe vfio_iommu_type1; modprobe vfio-pci
if [[ -e /sys/module/igbvf ]]; then modprobe -r igbvf || true; fi
printf '# ovsci owned\nsoftdep igbvf pre: mock_smartnic\n' > /etc/modprobe.d/ovsci-igbvf.conf
insmod "$MOCK_SRC/driver/mock_smartnic.ko" \
  target_pf="$PF_BDF" allow_igb_emulation=1 vdpa_vfs="$VDPA_VF" \
  || fail "mock_smartnic did not load"
printf '%s\n' mock_smartnic_pf > "$P/driver_override"
printf '%s\n' "$PF_BDF" > "$P/driver/unbind"
printf '%s\n' "$PF_BDF" > /sys/bus/pci/drivers/mock_smartnic_pf/bind \
  || fail "the PF did not bind to mock_smartnic_pf"
[[ $(basename "$(readlink -f "$P/driver")") == mock_smartnic_pf ]] || fail "PF driver is wrong"
modprobe igbvf || true

# ------------------------------------------------------------------- VFs ----
printf '1\n' > "$P/sriov_drivers_autoprobe"
printf '%s\n' "$NUM_VFS" > "$P/sriov_numvfs" || fail "VF creation failed"
# VF driver binding can lag VF creation (module autoload plus probe); wait
# for every VF to be owned by the mock before touching the topology.
wait_vf_mock() {
  local vf=$1 i=0
  while ((i < 30)); do
    [[ $(basename "$(readlink -f "$vf/driver" 2>/dev/null)" 2>/dev/null) == mock_smartnic_vf ]] && return 0
    sleep 1; ((i+=1))
  done
  return 1
}
for ((i = 0; i < NUM_VFS; i++)); do
  vf=$(readlink -f "$P/virtfn$i"); bdf=${vf##*/}
  [[ $(cat "$vf/device") == 0x10ca ]] || fail "unexpected VF identity $bdf"
  wait_vf_mock "$vf" || fail "VF $bdf did not bind to mock_smartnic_vf"
  [[ $(basename "$(readlink -f "$vf/driver")") == mock_smartnic_vf ]] \
    || fail "VF $bdf did not bind to mock_smartnic_vf"
done

devlink dev eswitch set "pci/$PF_BDF" mode switchdev
devlink dev eswitch show "pci/$PF_BDF"

# --------------------------------------------------------------- facts ----
UPLINK=$(find "$P/net" -mindepth 1 -maxdepth 1 -printf '%f\n')
[[ $(find "$P/net" -mindepth 1 -maxdepth 1 | wc -l) == 1 ]] || fail "expected one PF uplink"
ip link set dev "$UPLINK" up

# Sidecar: the virtio netdev that is neither the default-route NIC nor the PF.
DEFAULT_IF=$(ip -o route get 192.168.120.1 | grep -oP 'dev \K[^ ]+' | head -1)
SIDECAR=""
for d in /sys/class/net/*; do
  n=$(basename "$d"); [[ $n == "$DEFAULT_IF" || $n == "$UPLINK" || $n == lo ]] && continue
  [[ $(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null) == virtio_net ]] || continue
  SIDECAR=$n
done
[[ -n $SIDECAR ]] || fail "sidecar virtio NIC not found"
ip link set dev "$SIDECAR" up

# vDPA facts: exactly one child named after the VF BDF.
VDPA_BDF=$(readlink -f "$P/virtfn$VDPA_VF"); VDPA_BDF=${VDPA_BDF##*/}
VDPA_NAME=$(basename "$(readlink -f /sys/bus/vdpa/devices/$VDPA_BDF 2>/dev/null)" 2>/dev/null || true)
[[ -n $VDPA_NAME && -d /sys/bus/vdpa/devices/$VDPA_BDF ]] || fail "the vDPA child $VDPA_BDF is missing"
VDPA_DRIVER=$(basename "$(readlink -f /sys/bus/vdpa/devices/$VDPA_BDF/driver)")
[[ $VDPA_DRIVER == vhost_vdpa ]] || fail "the vDPA child is on $VDPA_DRIVER, expected vhost_vdpa"
mapfile -t vdpa_chardevs < <(ls /dev/vhost-vdpa-* 2>/dev/null || true)
((${#vdpa_chardevs[@]} == 1)) || fail "expected exactly one vhost-vdpa chardev, got ${vdpa_chardevs[*]:-none}"
VDPA_CHARDEV=${vdpa_chardevs[0]}
[[ -c $VDPA_CHARDEV ]] || fail "$VDPA_CHARDEV is not a character device"
VDPA_NODE=$(basename "$VDPA_CHARDEV")

# NM: leave the fixture devices alone from here on.
{
  echo "[device-ovsci-mock]"
  echo "match-device=interface-name:msnic*"
  echo "managed=0"
  printf '[device-ovsci-pf]\nmatch-device=path:pci-%s\nmanaged=0\n' "$PF_BDF"
  printf '[device-ovsci-sidecar]\nmatch-device=interface-name:%s\nmanaged=0\n' "$SIDECAR"
} > /etc/NetworkManager/conf.d/90-ovsci.conf
systemctl is-active --quiet NetworkManager && nmcli general reload conf || true

jq -n \
  --arg pf "$PF_BDF" --arg uplink "$UPLINK" --arg sidecar "$SIDECAR" \
  --arg vdpa_pci "$VDPA_BDF" --arg vdpa_name "$VDPA_NAME" \
  --arg vdpa_chardev "/dev/$VDPA_NODE" --arg vdpa_mgmtdev "pci/$VDPA_BDF" \
  --argjson num_vfs "$NUM_VFS" --argjson vdpa_vf "$VDPA_VF" --argjson vfio_vf "$VFIO_VF" \
  '{pf:$pf, uplink:$uplink, sidecar:$sidecar, num_vfs:$num_vfs,
    vdpa:{vf:$vdpa_vf, pci:$vdpa_pci, name:$vdpa_name,
          chardev:$vdpa_chardev, mgmtdev:$vdpa_mgmtdev},
    vfs:[]}' > "$FACTS"
for ((i = 0; i < NUM_VFS; i++)); do
  vf=$(readlink -f "$P/virtfn$i"); bdf=${vf##*/}
  netdev=$(find "$vf/net" -mindepth 1 -maxdepth 1 -printf '%f\n' | head -1)
  rep=$(devlink -j port show "pci/$PF_BDF/$((i + 1))" | jq -r --arg k "pci/$PF_BDF/$((i+1))" '.port[$k].netdev // empty')
  mac=$(cat "/sys/class/net/$netdev/address")
  role=spare
  [[ " ${VFIO_VF[*]} " == *" $i "* ]] && role=vfio
  [[ " ${KERNEL_VFS[*]} " == *" $i "* ]] && role=kernel
  [[ $i == "$VDPA_VF" ]] && role=vdpa
  ip link set dev "$netdev" up
  ip link set dev "$rep" up
  jq --arg bdf "$bdf" --arg netdev "$netdev" --arg rep "$rep" --arg mac "$mac" \
     --arg role "$role" --argjson vf "$i" \
     '.vfs += [{vf:$vf, pci:$bdf, netdev:$netdev, rep:$rep, mac:$mac, role:$role}]' \
     "$FACTS" > "$FACTS.tmp" && mv "$FACTS.tmp" "$FACTS"
done
chmod 644 "$FACTS"
cat "$FACTS"
info "fixture ready: PF $PF_BDF uplink $UPLINK sidecar $SIDECAR vDPA $VDPA_BDF -> $VDPA_CHARDEV"
