#!/usr/bin/env bash
# GitHub-hosted QEMU functional suite for OVS-CNI. Runs on the standard
# ubuntu-latest (x86_64) runner: builds the exact checkout, boots a native
# Kubernetes CentOS Stream 9 VM (q35, emulated Intel 82576 igb PF, Intel guest
# IOMMU), binds the pinned mock driver, and executes the direct-binary and
# Kubernetes functional suites inside the guest.
#
# Every lane FAILS when a required fixture is missing. Modes:
#   veth kernel-vf vfio vdpa native-igb
set -Eeuo pipefail
cd "$(dirname "$0")/../.."   # repo root
ROOT=$PWD
OVSCI_TESTS="$ROOT/tests/qemu"
OVSCI_ARTIFACTS="$ROOT/test-reports/qemu"
mkdir -p "$OVSCI_ARTIFACTS"

# ------------------------------------------------------------------ pins ----
: "${KCLI_VERSION:=99.0.202612200915}"
: "${CENTOS_IMAGE_URL:=https://cloud.centos.org/centos/9-stream/x86_64/images/CentOS-Stream-GenericCloud-9-20261215.0.x86_64.qcow2}"
: "${CENTOS_IMAGE_SHA256:=fd6b277f092cef6552f7163b8bcafa51e89e7b0524f029fea09f76e845afc7ca}"
: "${K8S_VERSION:=1.36.1}"
: "${MULTUS_VERSION:=v4.3.2}"
: "${SNDP_VERSION:=v3.11.0}"
: "${CNI_PLUGINS_VERSION:=v1.0.1}"
: "${CNI_PLUGINS_SHA256:=5238fbb2767cbf6aae736ad97a7aa29167525dcd405196dfbc064672a730d3cf}"
: "${DPDK_IMAGE:=build-lane}"
: "${DPDK_BIN:=}"
: "${MOCK_DRIVER_REPO:=SchSeba/switchdev-mock-driver}"
: "${MOCK_DRIVER_REF:=9e2defa97c10a2504ccf9f5c0884336041ab8f3e}"
: "${CLUSTER_NAME:=ovsci}"
: "${MODES:=veth,kernel-vf,vfio,vdpa,native-igb}"
: "${KEEP_VM:=false}"

MGMT_NET_CIDR=192.168.120.0/24
WIRE_NET_CIDR=192.168.200.0/24
GUEST_MEM=8192
GUEST_CPUS=4
GUEST_DISK=30
VM="${CLUSTER_NAME}-ctlplane-0"
DOMAIN_SUFFIX="${CLUSTER_NAME}.lab"
NODE="$VM.$DOMAIN_SUFFIX"
STAGE=/tmp/ovsci-stage
HTTP_PORT=8099
export OVSCI_ARTIFACTS

log() { echo ":: $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
mode_enabled() { [[ ",$MODES," == *",$1,"* ]]; }
# kcli logs into centos9stream as the unprivileged cloud-user, so every guest
# command runs through a passwordless sudo. Both forms pipe the script to a
# remote root bash: heredoc on stdin, or the single command string on stdin.
# kcli double-quotes the remote command, so never embed guest commands in it.
gssh() {
  if [[ $# -eq 0 ]]; then
    sudo -n kcli ssh "$VM" "sudo bash -s"
  else
    printf '%s\n' "$*" | sudo -n kcli ssh "$VM" "sudo bash -s"
  fi
}

requires_modes() {
  mode_enabled veth || mode_enabled kernel-vf || mode_enabled vfio || mode_enabled vdpa
}

# ----------------------------------------------------------- host setup ----
host_setup() {
  log "Freeing disk"
  df -h / | tee "$OVSCI_ARTIFACTS/disk-before.txt"
  sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache /usr/local/share/boost || true
  sudo docker image prune --all --force >/dev/null 2>&1 || true

  log "KVM preflight"
  [[ -e /dev/kvm ]] || die "/dev/kvm is absent; KVM is required"
  echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
  sudo udevadm control --reload-rules
  sudo udevadm trigger --name-match=kvm
  sudo udevadm settle --timeout=30 || true
  local i
  for i in $(seq 1 15); do
    [[ -r /dev/kvm && -w /dev/kvm ]] && break
    # The udev worker applies the rule asynchronously; give it a moment.
    sleep 2
  done
  ls -la /dev/kvm
  [[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not accessible"

  log "Installing the virtualization stack"
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends \
    qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients \
    virtinst bridge-utils libguestfs-tools genisoimage dnsmasq-base \
    python3-pip jq kmod net-tools curl podman >/dev/null
  sudo pip3 install --break-system-packages "kcli==$KCLI_VERSION" >/dev/null
  sudo systemctl enable --now libvirtd
  sudo systemctl start virtlogd || true
  sudo mkdir -p /var/lib/libvirt/images
  sudo virsh pool-define-as default dir --target /var/lib/libvirt/images >/dev/null 2>&1 || true
  sudo virsh pool-build default >/dev/null 2>&1 || true
  sudo virsh pool-start default >/dev/null 2>&1 || true
  sudo virsh pool-autostart default >/dev/null 2>&1 || true
  sudo mkdir -p /root/.ssh
  sudo ssh-keygen -t rsa -b 2048 -f /root/.ssh/id_rsa -N "" >/dev/null 2>&1 || true
  sudo chmod 700 /root/.ssh
  sudo chmod 600 /root/.ssh/id_rsa
  kcli version
  sudo -n kcli list host >/dev/null || die "kcli cannot reach libvirt"
  # ubuntu-latest usually ships kubectl; fall back to the pinned binary.
  if ! command -v kubectl >/dev/null; then
    sudo curl -sfL "https://dl.k8s.io/release/v${K8S_VERSION#v}/bin/linux/amd64/kubectl" \
      -o /usr/local/bin/kubectl
    sudo chmod 755 /usr/local/bin/kubectl
  fi
  kubectl version --client=true 2>/dev/null | head -1 || true

  {
    echo "host: $(uname -a)"
    grep PRETTY /etc/os-release
    dpkg-query -W qemu-system-x86 libvirt-daemon-system 2>/dev/null || true
    kcli version
  } > "$OVSCI_ARTIFACTS/host-env.txt"
}

# -------------------------------------------------------------- builds ----
build_candidate() {
  log "Building the exact checkout with the production build entry"
  make install-go >/dev/null
  export PATH="$ROOT/build/_output/bin/go/bin:$PATH"
  export GOFLAGS=-mod=vendor
  mkdir -p "$STAGE/bin"
  for c in plugin:ovs mirror-producer:ovs-mirror-producer mirror-consumer:ovs-mirror-consumer marker:marker; do
    local dir=${c%%:*} out=${c##*:}
    (cd "cmd/$dir" && CGO_ENABLED=0 go build -tags no_openssl -o "$STAGE/bin/$out" .)
  done
  # The Kubernetes e2e suite runs as a Ginkgo binary inside the guest
  # (next to the real kubelet/OVS), so node-level assertions are plain
  # local commands.
  log "Building the Kubernetes e2e test binary"
  (cd tests/kubernetes && CGO_ENABLED=0 go test -c -o "$STAGE/bin/kubernetes-tests.test" .)
  {
    echo "source_revision=$(git rev-parse HEAD)"
    sha256sum "$STAGE"/bin/*
  } > "$OVSCI_ARTIFACTS/candidate-build.txt"
  cat "$OVSCI_ARTIFACTS/candidate-build.txt"
}

# The DPDK consumer (dpdk-testpmd) comes from the in-PR Dockerfile build:
# DPDK_IMAGE=build-lane takes the binary the workflow's dpdk-image lane
# exported (DPDK_BIN, downloaded artifact); any other value is an image ref
# the runner pulls to extract /usr/local/bin/dpdk-testpmd from. The
# baseline-ISA build is the point: the old prebuilt image carried
# -march=native AVX-512 code that SIGILLs on part of the runner fleet.
fetch_dpdk() {
  log "Fetching the DPDK consumer (source: ${DPDK_IMAGE:-build-lane})"
  if [[ -z ${DPDK_IMAGE:-} || $DPDK_IMAGE == build-lane ]]; then
    [[ -n ${DPDK_BIN:-} && -x $DPDK_BIN ]] \
      || die "DPDK_BIN ($DPDK_BIN) is missing; the dpdk-image lane artifact did not arrive"
    cp "$DPDK_BIN" "$STAGE/bin/dpdk-testpmd"
    sha256sum "$STAGE/bin/dpdk-testpmd" | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
    echo "dpdk_source=in-run build (machine=default baseline)" \
      | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
    echo "dpdk_dockerfile=tests/qemu/dpdk.Dockerfile sha256=$(sha256sum "$ROOT/tests/qemu/dpdk.Dockerfile" | cut -d' ' -f1)" \
      | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
  else
    sudo -n podman pull "$DPDK_IMAGE" >/dev/null
    local digest
    digest=$(sudo -n podman inspect --format '{{.Digest}}' "$DPDK_IMAGE")
    echo "dpdk_image=$DPDK_IMAGE digest=$digest" | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
    sudo -n podman run --rm -v "$STAGE":/stage:Z "$DPDK_IMAGE" \
      cp /usr/local/bin/dpdk-testpmd /stage/bin/dpdk-testpmd
    sha256sum "$STAGE/bin/dpdk-testpmd" | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
  fi
  [[ -x "$STAGE/bin/dpdk-testpmd" ]] || die "dpdk-testpmd was not staged"
}

fetch_fixtures() {
  log "Fetching pinned fixtures"
  mkdir -p "$STAGE/cni"
  local tgz="$STAGE/cni-plugins.tgz"
  curl -sfL "https://github.com/containernetworking/plugins/releases/download/$CNI_PLUGINS_VERSION/cni-plugins-linux-amd64-$CNI_PLUGINS_VERSION.tgz" -o "$tgz"
  [[ $(sha256sum "$tgz" | cut -d' ' -f1) == "$CNI_PLUGINS_SHA256" ]] || die "CNI plugins digest mismatch"
  tar -C "$STAGE/cni" -xzf "$tgz" ./host-local ./loopback ./static ./ptp ./dhcp ./portmap
  curl -sfL "https://github.com/k8snetworkplumbingwg/multus-cni/raw/$MULTUS_VERSION/deployments/multus-daemonset-thick.yml" \
    -o "$STAGE/multus-thick.yml"
  if [[ -n ${MULTUS_MANIFEST_SHA256:-} ]]; then
    [[ $(sha256sum "$STAGE/multus-thick.yml" | cut -d' ' -f1) == "$MULTUS_MANIFEST_SHA256" ]] \
      || die "pinned Multus manifest digest mismatch"
  fi
  sha256sum "$STAGE/multus-thick.yml" | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
  curl -sfL "https://github.com/$MOCK_DRIVER_REPO/archive/$MOCK_DRIVER_REF.tar.gz" -o "$STAGE/mock-driver.tar.gz"
  echo "mock_driver=$MOCK_DRIVER_REPO@$MOCK_DRIVER_REF sha256=$(sha256sum "$STAGE/mock-driver.tar.gz" | cut -d' ' -f1)" \
    | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
  rm -rf "$STAGE/tests"
  cp -r "$OVSCI_TESTS" "$STAGE/tests"
  local ksha
  ksha=$(curl -sfL "https://dl.k8s.io/release/v${K8S_VERSION#v}/bin/linux/amd64/kubectl.sha256")
  curl -sfL "https://dl.k8s.io/release/v${K8S_VERSION#v}/bin/linux/amd64/kubectl" -o "$STAGE/bin/kubectl"
  [[ $(sha256sum "$STAGE/bin/kubectl" | cut -d' ' -f1) == "$ksha" ]] \
    || die "kubectl digest mismatch"
  echo "kubectl sha256=$ksha" | tee -a "$OVSCI_ARTIFACTS/candidate-build.txt"
}

# ------------------------------------------------------------------ VM ----
vm_create() {
  log "Creating libvirt networks"
  sudo -n kcli delete network "${CLUSTER_NAME}-mgmt" -y >/dev/null 2>&1 || true
  sudo -n kcli delete network "${CLUSTER_NAME}-wire" -y >/dev/null 2>&1 || true
  sudo -n kcli create network -c "$MGMT_NET_CIDR" "${CLUSTER_NAME}-mgmt"
  # Two-port isolated bridge: the emulated igb PF TAP and the guest sidecar NIC.
  sudo -n kcli create network -c "$WIRE_NET_CIDR" --nodhcp -i "${CLUSTER_NAME}-wire"

  log "Ensuring the pinned CentOS Stream 9 image"
  if ! sudo -n kcli list image 2>/dev/null | grep -q centos9stream; then
    curl -sfL "$CENTOS_IMAGE_URL" -o "$STAGE/centos9.qcow2"
    [[ $(sha256sum "$STAGE/centos9.qcow2" | cut -d' ' -f1) == "$CENTOS_IMAGE_SHA256" ]] \
      || die "CentOS image digest mismatch"
    sudo -n kcli download image -P "url=file://$STAGE/centos9.qcow2" centos9stream
  fi

  log "Writing the kcli plan"
  cat > "$STAGE/plan.yaml" <<EOF
version: $K8S_VERSION
ctlplane_memory: $GUEST_MEM
ctlplane_numcpus: $GUEST_CPUS
pool: default
disk_size: $GUEST_DISK
network: ${CLUSTER_NAME}-mgmt
api_ip: 192.168.120.250
virtual_router_id: 120
domain: $DOMAIN_SUFFIX
ctlplanes: 1
workers: 0
ingress: false
machine: q35
engine: crio
sdn: flannel
autolabeller: false
# The bootstrap would otherwise deploy multus from master, and replacing a
# running multus pod on this single node deadlocks (kubelet needs the very
# CNI server being terminated to finish the sandbox teardown). Let the
# pinned v4.3.2 DaemonSet in kubernetes-deploy.sh be the first and only
# multus: it rolls out cleanly onto flannel-only networking.
multus: false
# Adds the QEMU intel-iommu device (with intremap, caching-mode and split
# ioapic). QEMU's intel-iommu translates every emulated PCI device on the
# bus, which is what gives the igb PF/VFs viable per-device guest IOMMU
# groups; a net-level vfio flag would add a second, bare iommu device that
# QEMU rejects ("does not support multiple vIOMMUs for x86 yet").
iommu: true
vmrules:
  - $VM:
      # kcli vmrules REPLACE the per-VM nets from the cluster plan, so the
      # management network must be listed first or the cluster create hangs
      # with no API path to the VM.
      nets:
        - name: ${CLUSTER_NAME}-mgmt
        - name: ${CLUSTER_NAME}-wire
          type: igb
          noconf: true
        - name: ${CLUSTER_NAME}-wire
          type: virtio
          noconf: true
EOF

  log "Creating the cluster (output streams with PYTHONUNBUFFERED)"
  sudo -n env PYTHONUNBUFFERED=1 kcli create cluster generic --paramfile "$STAGE/plan.yaml" "$CLUSTER_NAME"
  export KUBECONFIG="$STAGE/kubeconfig"
  sudo cp "/root/.kcli/clusters/$CLUSTER_NAME/auth/kubeconfig" "$STAGE/kubeconfig" 2>/dev/null \
    || sudo cp "$HOME/.kcli/clusters/$CLUSTER_NAME/auth/kubeconfig" "$STAGE/kubeconfig"
  sudo chown "$(id -un)" "$STAGE/kubeconfig"
  kubectl wait --for=condition=ready node/"$NODE" --timeout=900s \
    || { kubectl get nodes -o wide; die "node did not become ready"; }
  kubectl taint nodes "$NODE" node-role.kubernetes.io/control-plane- 2>/dev/null || true
  kubectl label node "$NODE" node-role.kubernetes.io/worker= --overwrite
  sudo -n virsh dumpxml "$VM" > "$OVSCI_ARTIFACTS/domain.xml" || true
}

guest_prepare() {
  log "Preparing the guest: packages, kernel args, hugepages"
  gssh <<'EOF'
set -euxo pipefail
# Kernel args: Intel guest IOMMU for the VFIO lane and pci=realloc for igb.
grubby --update-kernel=DEFAULT --args="intel_iommu=on iommu=pt pci=realloc"
# Build deps and OVS for the RUNNING kernel; no kernel upgrade. numactl-libs
# and zlib are the dynamic dependencies of the static DPDK consumer build.
dnf install -y gcc make elfutils-libelf-devel numactl-libs zlib \
  "kernel-devel-$(uname -r)" \
  iproute ethtool pciutils kmod jq python3 rsync tar gzip which iputils tcpdump \
  kernel-modules-extra 2>/dev/null || dnf install -y gcc make elfutils-libelf-devel numactl-libs zlib "kernel-devel-$(uname -r)"
dnf install -y centos-release-nfv-openvswitch || true
dnf install -y openvswitch3.5 2>/dev/null || dnf install -y openvswitch
systemctl enable --now openvswitch
modprobe openvswitch || true
ovs-vsctl --version
# vDPA + VFIO module set and hugepages for the DPDK consumers. Missing
# modules hard-fail later where the fixture that needs them is attested.
modprobe vdpa || true; modprobe vhost_vdpa || true; modprobe vhost_iotlb || true; modprobe vringh || true
modprobe vfio || true; modprobe vfio_iommu_type1 || true; modprobe vfio-pci || true
mkdir -p /var/huge
mount | grep -q /var/huge || mount -t hugetlbfs nodev /var/huge
echo "vm.nr_hugepages = 512" > /etc/sysctl.d/99-ovsci-hugepages.conf
sysctl -p /etc/sysctl.d/99-ovsci-hugepages.conf
# Keep NetworkManager away from the dedicated PF, sidecar and VF netdevs
# (VFs number sequentially after eth0-eth2; NM activating one would hold
# the netdev and drag the wire bridge into DHCP noise).
cat > /etc/NetworkManager/conf.d/90-ovsci.conf <<NM
[device-ovsci-pf]
match-device=interface-name:eth1,interface-name:eth2,interface-name:eth3,interface-name:eth4,interface-name:eth5,interface-name:eth6,interface-name:eth7,interface-name:eth8,interface-name:eth9,interface-name:msnic*
managed=0
NM
systemctl is-active --quiet NetworkManager && nmcli general reload conf || true
echo "PREPARED $(uname -r)"
EOF
  log "Rebooting the guest for the IOMMU kernel args"
  sudo -n kcli restart vm "$VM"
  local i
  for i in $(seq 1 90); do
    if gssh 'echo up' >/dev/null 2>&1; then break; fi
    sleep 10
  done
  gssh 'echo "guest is back: $(uname -r)"; dmesg | grep -i -e DMAR -e IOMMU | head -5'
  # ssh can answer before keepalived re-serves the API VIP, so retry the
  # wait across transient connection refusals instead of dying on the first.
  export KUBECONFIG="$STAGE/kubeconfig"
  local j=0
  until kubectl wait --for=condition=ready node/"$NODE" --timeout=60s; do
    ((j+=1))
    if ((j >= 15)); then
      kubectl get nodes -o wide || true
      die "node not ready after reboot"
    fi
    sleep 10
  done
  # flannel/multus need a nudge after a reboot (proven DRA recovery path).
  kubectl -n kube-system delete pod -l k8s-app=kube-dns --ignore-not-found=true || true
  kubectl -n kube-system rollout restart daemonset kube-multus-ds 2>/dev/null || true
  kubectl -n kube-system rollout status daemonset kube-multus-ds --timeout=400s || true
  kubectl -n kube-system wait --for=condition=available deploy/coredns --timeout=400s
}

stage_transfer() {
  log "Staging artifacts into the guest over the management network"
  sudo -n python3 -m http.server "$HTTP_PORT" --directory "$STAGE" >/dev/null 2>&1 &
  local http_pid=$!
  local cleanup_transfer="sudo -n kill $http_pid 2>/dev/null || true"
  trap "$cleanup_transfer" RETURN
  sleep 1
  tar -C "$STAGE" -czf "$STAGE/tests.tar.gz" tests
  gssh <<EOF
set -euxo pipefail
mkdir -p /tmp/dl /opt/ovsci/bin /opt/cni/bin /var/run/ovsci-cni-calls
cd /tmp/dl
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/ovs
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/ovs-mirror-producer
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/ovs-mirror-consumer
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/marker
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/dpdk-testpmd
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/kubectl
curl -sfO http://192.168.120.1:$HTTP_PORT/bin/kubernetes-tests.test
curl -sfO http://192.168.120.1:$HTTP_PORT/cni-plugins.tgz
curl -sfO http://192.168.120.1:$HTTP_PORT/mock-driver.tar.gz
curl -sfO http://192.168.120.1:$HTTP_PORT/multus-thick.yml
curl -sfO http://192.168.120.1:$HTTP_PORT/tests.tar.gz
mv ovs /opt/ovsci/bin/ovs.real
mv ovs-mirror-producer ovs-mirror-consumer marker dpdk-testpmd kubectl kubernetes-tests.test /opt/ovsci/bin/
chmod 755 /opt/ovsci/bin/dpdk-testpmd
# The prebuilt testpmd links libnuma, libz and the rdma/mlx DSOs that the
# guest's NFV SIG OVS pull-in provides but the UBI9 test pods lack. Ship
# every resolved non-glibc dependency beside the binary for the pods'
# LD_LIBRARY_PATH (glibc stays the pod's own). The chmod above matters:
# ldd refuses a non-executable binary and the empty grep would trip
# pipefail.
ldd /opt/ovsci/bin/dpdk-testpmd | awk '/=> \// {print \$3}' \
  | { grep -vE '/(ld-linux|libc|libm|libpthread|libdl|librt|libgcc_s|libstdc)\.so' || true; } \
  | while read -r lib; do cp -L "\$lib" /opt/ovsci/bin/; done
ls /opt/ovsci/bin/ | grep -c '\.so' || true
ln -sf /opt/ovsci/bin/kubectl /usr/local/bin/kubectl
tar -xzf cni-plugins.tgz
mv host-local loopback static ptp dhcp portmap /opt/cni/bin/
tar -xzf tests.tar.gz
mv tests /opt/ovsci-tests
cp /opt/ovsci-tests/testdata/counting-ipam /opt/cni/bin/counting-ipam
cp multus-thick.yml /opt/ovsci/multus-thick.yml
mv mock-driver.tar.gz /opt/ovsci/
cd /opt/ovsci && tar -xzf mock-driver.tar.gz && mv switchdev-mock-driver-* mock-driver
chmod 755 /opt/ovsci/bin/* /opt/ovsci-tests/*.sh /opt/ovsci-tests/lib/*.sh \
  /opt/cni/bin/* /opt/ovsci-tests/testdata/*
# CI-only tee shim: records the exact delegate stdin/env/stdout of every CNI
# call, then execs the unchanged candidate binary unchanged.
cp /opt/ovsci/bin/ovs.real /opt/cni/bin/ovs.real
# The mirror delegates must sit in kubelet's CNI bin dir for the Ginkgo
# suite's mirror-chaining NADs.
cp /opt/ovsci/bin/ovs-mirror-producer /opt/ovsci/bin/ovs-mirror-consumer /opt/cni/bin/
sed -e 's#@OVSCA@#/opt/cni/bin/ovs.real#' /opt/ovsci-tests/testdata/ovs-shim > /opt/cni/bin/ovs
chmod 755 /opt/cni/bin/ovs /opt/cni/bin/counting-ipam
sha256sum /opt/cni/bin/ovs.real /opt/ovsci/bin/dpdk-testpmd
ls /opt/ovsci-tests
EOF
  gssh 'uname -a; grep PRETTY /etc/os-release; rpm -q openvswitch3.5 2>/dev/null || rpm -q openvswitch; ovs-vsctl --version | head -1; free -g | head -2' \
    > "$OVSCI_ARTIFACTS/guest-env.txt" || true
  # Stop the staging HTTP server and drop the RETURN trap so later function
  # returns cannot kill a recycled pid.
  eval "$cleanup_transfer"
  trap - RETURN
}

# ---------------------------------------------------------------- main ----
main() {
  [[ $# -gt 0 && $1 != all ]] && MODES=$1
  # Fail fast on a mistyped mode name instead of running a silently
  # reduced suite.
  local m
  for m in ${MODES//,/ }; do
    case $m in
      veth|kernel-vf|vfio|vdpa|native-igb) ;;
      *) die "unknown mode '$m' (veth,kernel-vf,vfio,vdpa,native-igb)" ;;
    esac
  done
  export MODES
  mkdir -p "$STAGE/bin"
  {
    echo "kcli=$KCLI_VERSION"
    echo "centos_image=$CENTOS_IMAGE_URL sha256=$CENTOS_IMAGE_SHA256"
    echo "k8s=$K8S_VERSION multus=$MULTUS_VERSION sndp=$SNDP_VERSION"
    echo "cni_plugins=$CNI_PLUGINS_VERSION dpdk_source=${DPDK_IMAGE:-build-lane}"
    echo "mock_driver=$MOCK_DRIVER_REPO@$MOCK_DRIVER_REF"
  } > "$OVSCI_ARTIFACTS/pins.txt"
  host_setup
  build_candidate
  fetch_dpdk
  fetch_fixtures
  vm_create
  guest_prepare
  stage_transfer

  # Native igb VF queue proof: must run BEFORE the mock driver binds the PF.
  if mode_enabled native-igb; then
    log "Running the native igb VF queue proof"
    gssh 'bash /opt/ovsci-tests/native-igb.sh' || die "native-igb proof failed"
  fi

  # Bind the mock driver and provision the device fixture.
  if requires_modes; then
    log "Provisioning the mock device fixture"
    gssh 'bash /opt/ovsci-tests/lib/guest-devices.sh' || die "device fixture failed"
  fi

  if requires_modes; then
    log "Running the direct CNI suite in the guest"
    gssh "MODES=$MODES bash /opt/ovsci-tests/direct-cni.sh" || die "direct CNI suite failed"
  fi

  if requires_modes; then
    log "Running the Kubernetes e2e suite (Ginkgo, in-guest)"
    export KUBECONFIG="$STAGE/kubeconfig"
    bash "$OVSCI_TESTS/kubernetes-deploy.sh"
    # The suite runs on the node itself: node commands execute locally
    # (OVS_NODE_EXEC=local) and the JUnit report joins the suite artifacts.
    gssh "mkdir -p /var/tmp/ovsci-results && cd /opt/ovsci && MODES=$MODES OVS_NODE_EXEC=local OVS_WORKER_NODE=$NODE KUBECONFIG=/etc/kubernetes/admin.conf /opt/ovsci/bin/kubernetes-tests.test -kubeconfig=/etc/kubernetes/admin.conf -ginkgo.v -ginkgo.no-color -test.timeout 40m -ginkgo.junit-report=/var/tmp/ovsci-results/junit-kubernetes-ginkgo.xml" \
      || die "kubernetes e2e suite failed"
  fi

  log "Suite complete"
}

main "$@"
