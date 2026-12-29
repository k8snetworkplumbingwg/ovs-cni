# Portable DPDK consumer image for the OVS-CNI QEMU suite.
#
# Builds dpdk-testpmd from the pinned DPDK 24.11.3 tarball with a baseline
# cpu instruction set (machine=default maps to the x86 generic baseline),
# because the GitHub-hosted fleet mixes Xeon generations and AMD pools
# without AVX-512 and a native-march build crashes there during pre-main
# construction with SIGILL before printing anything. Only the PMDs the
# suite drives are compiled (virtio-user for vhost-vDPA, e1000 for the
# emulated igb VF), which also keeps the dynamic dependency set small.
#
# The QEMU suite consumes this via the workflow's dpdk-image lane; see
# tests/qemu/README.md and .github/workflows/qemu-e2e.yaml.
FROM quay.io/centos/centos:stream9

RUN dnf install -y --setopt=install_weak_deps=false \
      gcc gcc-c++ make tar xz python3 python3-pip \
      numactl-libs zlib \
    && dnf clean all \
    # meson/ninja/pyelftools from pip so the build does not depend on the
    # distro versions (same recipe the earlier in-guest builds proved;
    # CentOS Stream 9's pip has no externally-managed marker).
    && pip3 install "meson>=1.0" ninja pyelftools

ARG DPDK_VERSION=24.11.3
ARG DPDK_SHA256=d5ae4cfaef05d6aa491af643d61b83d840e53ced96f9c9f60fda986313ed84b2
RUN curl -fsSLO "https://static.dpdk.org/rel/dpdk-${DPDK_VERSION}.tar.xz" \
    && echo "${DPDK_SHA256}  dpdk-${DPDK_VERSION}.tar.xz" | sha256sum -c - \
    && tar -xJf "dpdk-${DPDK_VERSION}.tar.xz" \
    # The static.dpdk.org tarball of a stable release extracts as
    # dpdk-stable-<version>, not dpdk-<version>.
    && cd dpdk-stable-${DPDK_VERSION} \
    && meson setup build \
         -Dmachine=default \
         -Dtests=false \
         -Dexamples= \
         -Dmax_numa_nodes=1 \
         -Denable_drivers=net/virtio,net/e1000 \
         --buildtype=release \
    && ninja -C build app/dpdk-testpmd \
    && install -m 0755 build/app/dpdk-testpmd /usr/local/bin/dpdk-testpmd \
    && cd / \
    && rm -rf "dpdk-stable-${DPDK_VERSION}" "dpdk-${DPDK_VERSION}.tar.xz"

# Execute the binary once inside the image: constructors and EAL init run
# before any output is produced, so this catches an unusable build early.
# (EAL has no --version option; a quit-from-stdin session drives full init.
# --no-huge and a tiny pool because build containers carry no hugepages and
# no room for the default ~370MB mbuf pool.)
RUN echo quit | /usr/local/bin/dpdk-testpmd --no-huge --no-pci -- --total-num-mbufs=2048 -i
