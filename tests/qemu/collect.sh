#!/usr/bin/env bash
# Diagnostics collection for the QEMU functional suite. Runs partly on the
# runner (libvirt/QEMU state) and partly in the guest (devices, OVS, cluster).
# No credentials or private keys are collected. Usage:
#   collect.sh <artifacts-dir>
set -Eeuo pipefail
ART=${1:-test-reports/qemu}
CLUSTER_NAME=${CLUSTER_NAME:-ovsci}
VM="${CLUSTER_NAME}-ctlplane-0"
mkdir -p "$ART/runner" "$ART/guest"

log() { echo ":: collect: $*"; }

log "runner-side state"
{
  sudo -n kcli list vm 2>/dev/null || true
  sudo -n virsh list --all 2>/dev/null || true
  sudo -n virsh dumpxml "$VM" 2>/dev/null > "$ART/runner/domain.xml" || true
  sudo -n kcli list network 2>/dev/null || true
  sudo -n kcli info "$VM" 2>/dev/null || true
} > "$ART/runner/host-state.txt" 2>&1 || true
sudo -n journalctl -u libvirtd --no-pager -n 200 > "$ART/runner/libvirtd.log" 2>/dev/null || true
# QEMU console output of the guest: boot messages, cloud-init and kubeadm
# progress all land here, which makes a stuck cluster create diagnosable.
sudo -n cat "/var/log/libvirt/qemu/${VM}.log" > "$ART/runner/qemu-console.log" 2>/dev/null \
  || sudo -n find /var/log/libvirt/qemu -name "*.log" -exec cp {} "$ART/runner/" \; 2>/dev/null || true
for n in "${CLUSTER_NAME}-mgmt" "${CLUSTER_NAME}-wire"; do
  sudo -n virsh net-dumpxml "$n" > "$ART/runner/net-$n.xml" 2>/dev/null || true
done
df -h / > "$ART/runner/disk.txt" || true

log "guest-side state"
run_guest_collect() {
  # The guest commands must run as root (kcli logs in as cloud-user).
  sudo -n kcli ssh "$VM" "sudo bash -s" <<'EOF'
set +e
D=/tmp/ovsci-collect
mkdir -p $D
mkdir -p $D/{sys,ovs,tc,k8s,cni,dpdk,logs}
dmesg --level=emerg,alert,crit,err,warn | tail -n 400 > $D/logs/dmesg.log
uname -a > $D/logs/uname.txt
lspci -Dnnk > $D/sys/lspci.txt 2>&1
for d in /sys/bus/pci/devices/*; do
  [ -e "$d/sriov_numvfs" ] && {
    b=$(basename "$d")
    echo "== $b numvfs=$(cat "$d/sriov_numvfs") totalvfs=$(cat "$d/sriov_totalvfs") driver=$(basename "$(readlink -f "$d/driver")")"
  }
done > $D/sys/sriov.txt
devlink -j dev show > $D/sys/devlink-dev.json 2>&1
devlink -j port show > $D/sys/devlink-ports.json 2>&1
devlink dev eswitch show > $D/sys/eswitch.txt 2>&1
ls -la /sys/bus/vdpa/devices/ > $D/sys/vdpa-list.txt 2>&1
for v in /sys/bus/vdpa/devices/*; do
  [ -d "$v" ] || continue
  echo "== $v driver=$(basename "$(readlink -f "$v/driver")")"
  ls -la "$v" 2>/dev/null | head -20
done > $D/sys/vdpa-devices.txt 2>&1
ls -la /dev/vhost-vdpa-* /dev/vfio 2>&1 > $D/sys/devices.txt
ip -d link > $D/sys/ip-link.txt 2>&1
ip -j addr > $D/sys/ip-addr.json 2>&1
cat /proc/cmdline > $D/sys/cmdline.txt
cat /proc/meminfo | head -5 > $D/sys/meminfo.txt
cat /sys/kernel/debug/mock_smartnic/*/stats > $D/sys/mock-stats.txt 2>&1
cat /sys/kernel/debug/mock_smartnic/*/flows > $D/sys/mock-flows.txt 2>&1
ovs-vsctl --timeout=5 show > $D/ovs/show.txt 2>&1
ovs-vsctl --timeout=5 list Open_vSwitch > $D/ovs/ovs.txt 2>&1
ovs-vsctl --timeout=5 list Mirror > $D/ovs/mirrors.txt 2>&1
ovs-vsctl --timeout=5 list Interface > $D/ovs/interfaces.txt 2>&1
ovs-appctl dpctl/dump-flows --names > $D/ovs/flows.txt 2>&1
ovs-appctl dpctl/dump-flows --names type=offloaded > $D/ovs/flows-offloaded.txt 2>&1
for r in $(ovs-vsctl --timeout=5 list-br); do
  ovs-vsctl --timeout=5 list-ports "$r" >> $D/ovs/ports.txt
done 2>&1
for d in $(devlink -j port show | jq -r '.port[] | select(.flavour=="pcivf") | .netdev // empty'); do
  tc -s -d -j filter show dev "$d" ingress >> $D/tc/filters.json
done 2>&1
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl get nodes -o wide > $D/k8s/nodes.txt 2>&1
kubectl get pods -A -o wide > $D/k8s/pods.txt 2>&1
kubectl get events -A --sort-by=.lastTimestamp | tail -80 > $D/k8s/events.txt 2>&1
kubectl -n kube-system describe daemonset kube-sriov-device-plugin > $D/k8s/sriovdp.txt 2>&1
kubectl -n kube-system logs daemonset/kube-sriov-device-plugin --tail=200 > $D/k8s/sriovdp.log 2>&1
kubectl -n kube-system logs daemonset/kube-multus-ds --tail=200 > $D/k8s/multus.log 2>&1
kubectl -n ovsci-pods get pods -o json > $D/k8s/ovsci-pods.json 2>&1
kubectl get nodes -o json | jq '[.items[].status.allocatable]' > $D/k8s/allocatable.json 2>&1
journalctl -u kubelet --no-pager -n 300 > $D/logs/kubelet.log 2>&1
journalctl -u openvswitch --no-pager -n 200 > $D/logs/ovs.log 2>&1
journalctl --no-pager -n 300 > $D/logs/journal.log 2>&1
crictl ps -a > $D/k8s/crictl.txt 2>&1
cp /tmp/*testpmd*.out $D/dpdk/ 2>/dev/null
ls -la /var/run/k8s.cni.cncf.io/devinfo/dp > $D/cni/devinfo-ls.txt 2>&1
cat /var/run/k8s.cni.cncf.io/devinfo/dp/*.json > $D/cni/devinfo.json 2>&1
ls -la /var/run/ovsci-cni-calls > $D/cni/shim-ls.txt 2>&1
mkdir -p $D/cni/shim && cp -r /var/run/ovsci-cni-calls/* $D/cni/shim/ 2>/dev/null
cat /var/run/ovsci-cni-calls/counting-ipam.log > $D/cni/counting-ipam.log 2>&1
cat /opt/ovsci/device-facts.json > $D/sys/device-facts.json 2>&1
ls -la /var/tmp/ovsci-results 2>/dev/null >> $D/logs/results-ls.txt
cp -r /var/tmp/ovsci-results/* $D/ 2>/dev/null
grep -iE 'vdpa|vfio|igb|mock_smartnic|vringh' $D/logs/dmesg.log | head -100 > $D/logs/driver-mentions.txt
tar -C /tmp -czf /tmp/ovsci-collect.tgz ovsci-collect
EOF
  sudo -n kcli scp "$VM:/tmp/ovsci-collect.tgz" "$ART/guest/collect.tgz" 2>/dev/null \
    || { sudo -n kcli ssh "$VM" 'cat /tmp/ovsci-collect.tgz' > "$ART/guest/collect.tgz" 2>/dev/null || true; }
  tar -C "$ART/guest" -xzf "$ART/guest/collect.tgz" 2>/dev/null || true
}

if sudo -n kcli list vm 2>/dev/null | grep -q "$VM"; then
  run_guest_collect || true
fi

log "collected into $ART"
find "$ART" -type f | head -50
