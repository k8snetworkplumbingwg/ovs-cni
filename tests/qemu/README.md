# QEMU functional suite

This lane runs the unchanged OVS-CNI candidate binary against a real
Kubernetes node booted as a QEMU VM on the standard GitHub-hosted runner,
with a real kernel, real OVS, real kubelet/CRI-O, real Multus and the real
SR-IOV device plugin. It covers every existing attachment path:

| Mode | Evidence |
| --- | --- |
| `veth` | ADD/CHECK/DEL lifecycle, IPAM, mirror producer/consumer chaining, VLAN access/trunk isolation, MTU, `ofport_request`, `interface_type: system`, drop control and recovery, two-way nonce traffic |
| `kernel-vf` | mock switchdev VF move/rename/restore, two co-located allocations, representor mapping, CHECK, two-way traffic, TC flower offload with `in_hw` and mock hit counters |
| `vfio` | exact-VF rebind to `vfio-pci` under a viable guest IOMMU group, retained representor/PF metadata, no pod netdev, no IPAM ADD/CHECK, IPAM DEL asymmetry (counting fixture), DEL retains the VFIO binding |
| `vdpa` | PCI-keyed discovery, vhost char device, live config MAC/MTU, CHECK with prevResult, cache-based DEL after metadata removal, MTU path, DPDK virtio-user consumer, two-way packets through OVS, drop control and recovery |
| `native-igb` | DPDK 82576 VF PMD drives the stock emulated QEMU igb VF rings through the PF TAP: the prerequisite for any VFIO packet claim |

A selected lane fails when its fixture is missing; nothing skips silently.

## Topology

One CentOS Stream 9 VM (q35, KVM, Intel guest IOMMU) hosts a schedulable
kubeadm cluster (CRI-O, Flannel) with:

- a virtio management NIC,
- a dedicated emulated Intel 82576 igb PF on an isolated two-port bridge,
- a virtio sidecar NIC on the same bridge (wire counterpart),
- the pinned mock driver (`SchSeba/switchdev-mock-driver` at the commit
  recorded in `.github/workflows/qemu-e2e.yaml`) bound to the PF,
- five VFs with representors, one rebindable to `vfio-pci` and one carrying
  the mock's opt-in PCI-backed vhost-vDPA endpoint.

Multus is the pinned v4.3.2 thick DaemonSet; the device plugin is the stock
v3.11.0 image with a fixture ConfigMap and a read-only `/dev` mount for vDPA
discovery. Production code of every component is unchanged; the only
additions are the CI-only tee shim in `/opt/cni/bin/ovs` (records the exact
delegate stdin/env/stdout and execs the real candidate binary) and a
counting IPAM fixture that records IPAM invocations.

## Layout

- `run.sh` — runner-side orchestration: host bootstrap, candidate build
  (including the Kubernetes e2e Ginkgo binary), DPDK consumer staging,
  VM/cluster bring-up, staging, phase execution.
- `dpdk.Dockerfile` — builds the portable DPDK 24.11.3 consumer image
  (`-Dmachine=default` baseline ISA, virtio + e1000 PMDs only); the
  workflow's `dpdk-image` lane builds it and hands the binary to the suite
  job, so the test lane pays no build time. When the image moves to a
  registry, switching the suite over is the `DPDK_IMAGE` default in the
  workflow (and dropping the build lane).
- `dpdk-preflight.py` — build-lane check that the binary carries no
  AVX-512 code (the runner fleet is heterogeneous; a native-march build
  SIGILLs during pre-main construction on non-AVX-512 hosts).
- `native-igb.sh` — guest: the native QEMU igb VF queue proof (runs before
  the mock driver binds the PF).
- `lib/guest-devices.sh` — guest: builds and binds the mock driver, creates
  the VF/representor topology, publishes the vDPA endpoint, writes
  `/opt/ovsci/device-facts.json`.
- `lib/common.sh` — guest: shared suite helpers (case results, JUnit/JSON
  reporting, CNI invocation, OVS and counter assertions).
- `direct-cni.sh` — guest: direct binary suite (real `ip netns` sandboxes,
  CNI 1.0.0 stdin, ADD/CHECK/DEL assertions).
- `kubernetes-deploy.sh` — runner: pinned Multus, the fixture marker
  DaemonSet (the staged candidate marker binary) and the SR-IOV device
  plugin deployment from the live device facts, one resource pool per
  selected mode.
- `collect.sh`, `cleanup.sh` — diagnostics and teardown.
- `testdata/` — pinned manifests and fixtures (device plugin DaemonSet,
  marker fixture DaemonSet, counting IPAM, tee shim, packet helpers).

The Kubernetes phase runs the repository's Ginkgo/Gomega e2e suite
(`tests/kubernetes`, the same suite the kind lane ran) inside the guest:
the generic pod/marker/mirror specs plus the device lanes (veth,
kernel-vf, vfio, vdpa) that replaced the former `kubernetes.sh` bash
suite. The lanes are environment agnostic: they discover the SR-IOV
topology from `devlink`/sysfs (the same vendor-neutral interface for
the pinned mock device and for real switchdev NICs) and adapt their
staging through `LANE_*` environment variables (resource pool names,
dpdk-testpmd path, shim records dir), so the same specs run on any node
that provides the fixtures — including bare metal. The test binary
executes on the node itself with `OVS_NODE_EXEC=local`, so node-level
assertions are plain local commands, and it emits its JUnit report into
the suite artifacts next to the direct-CNI results.

## Local iteration

The kernel module of the pinned mock driver can be compile-checked against
the exact guest kernel by extracting `kernel-devel-5.14.0-775.el9.x86_64`
and building out of tree; the suite itself requires the hosted runner (KVM).

## Pins

All versions live in `.github/workflows/qemu-e2e.yaml` and are recorded per
run in the artifacts: `pins.txt` (CentOS Stream 9 image digest, kcli,
Kubernetes, Multus, device plugin, CNI plugins, DPDK consumer source,
mock driver commit) and `candidate-build.txt` (source revision, binary
digests, the DPDK Dockerfile digest and the built dpdk-testpmd sha256).
The DPDK consumer is built in-run by the `dpdk-image` lane from
`dpdk.Dockerfile`: pinned DPDK 24.11.3 tarball, baseline
`cpu_instruction_set` for portability across the mixed runner fleet.
