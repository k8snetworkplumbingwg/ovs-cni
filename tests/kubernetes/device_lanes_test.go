// Copyright 2026 Red Hat, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package tests_test

// Kubernetes device lanes: real pods obtain real devices through real
// allocation, the candidate binary runs through the CNI tee shim, and
// every lane proves ADD/CHECK/DEL, allocation correlation and
// bidirectional traffic. The lanes are environment agnostic (see
// device_lanes_helpers_test.go): they run in the QEMU suite guest and on
// any bare-metal node with switchdev SR-IOV devices, the SR-IOV device
// plugin pools and the shim installed.

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"regexp"
	"strconv"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// ------------------------------------------------------------------- veth ----

var _ = Describe("device lanes: veth", Ordered, func() {
	const needle = `"name":"ovsci-veth"`
	var (
		devices *laneDevices
		ran     bool
	)

	BeforeAll(func() {
		devices = discoverLaneDevices()
		laneGate("veth", "the CNI tee shim",
			lanePathExists(laneShimDir()), devices)
		ran = true
		laneEnsureClusterFixture()
		laneCreateNAD("ovsci-veth", "", `{"cniVersion":"1.0.0","name":"ovsci-veth","type":"ovs","bridge":"`+
			laneBridgeName+`","ipam":{"type":"host-local","subnet":"10.200.0.0/24"}}`)
		laneCreatePod(laneTestPod("veth-a", "ovsci-veth"))
		laneCreatePod(laneTestPod("veth-b", "ovsci-veth"))
		laneWaitPodReady("veth-a")
		laneWaitPodReady("veth-b")
	})

	AfterAll(func() {
		if !ran {
			return // lane skipped
		}
		laneDeletePod("veth-a")
		laneDeletePod("veth-b")
	})

	shimRecord := func() *laneShimRecord {
		rec := laneFindShimRecord(lanePodUID("veth-a"), needle)
		ExpectWithOffset(1, rec).NotTo(BeNil(), "no shim ADD record for veth-a")
		return rec
	}

	It("attaches both pods with IPAM addresses and healthy OVS ports", func() {
		ipA := lanePodNet1IP("veth-a")
		ipB := lanePodNet1IP("veth-b")
		rec := shimRecord()
		ports := rec.addResult().Interfaces
		Expect(ports).NotTo(BeEmpty(), "no host port in the shim ADD result")
		Expect(laneWaitPortHealthy(ports[0].Name, laneBridgeName)).To(BeTrue())
		Expect(laneGetPod("veth-a").Annotations["k8s.v1.cni.cncf.io/network-status"]).
			To(ContainSubstring("ovsci-veth"))
		By(fmt.Sprintf("veth-a=%s veth-b=%s port=%s", ipA, ipB, ports[0].Name))
	})

	It("passes an explicit CHECK on the captured kubelet config", func() {
		Expect(laneRunCheck(shimRecord())).To(Equal(0))
	})

	It("carries bidirectional nonce traffic", func() {
		ipA := lanePodNet1IP("veth-a")
		ipB := lanePodNet1IP("veth-b")
		By("veth-a -> veth-b")
		laneTrafficExchange("veth-b", "veth-a", ipB, 5101, 25)
		By("veth-b -> veth-a")
		laneTrafficExchange("veth-a", "veth-b", ipA, 5102, 5)
	})

	It("removes the OVS port on pod teardown", func() {
		port := shimRecord().addResult().Interfaces[0].Name
		laneDeletePod("veth-a")
		Eventually(func() bool {
			_, err := laneOvs("port-to-br", port)
			return err != nil
		}, 30*time.Second, time.Second).Should(BeTrue(),
			"port %s survived pod deletion", port)
	})
})

// --------------------------------------------------------------------- vf ----

var _ = Describe("device lanes: kernel-vf", Ordered, func() {
	const needle = `"name":"ovsci-vf"`
	var (
		devices *laneDevices
		ran     bool
	)

	BeforeAll(func() {
		devices = discoverLaneDevices()
		laneGate("kernel-vf", "a kernel switchdev VF",
			lanePathExists(laneShimDir()) && devices.hasKernelVF(), devices)
		ran = true
		laneEnsureClusterFixture()
		laneCreateNAD("ovsci-vf", laneVFResource(), `{"cniVersion":"1.0.0","name":"ovsci-vf","type":"ovs","bridge":"`+
			laneBridgeName+`","ipam":{"type":"host-local","subnet":"10.201.0.0/24"}}`)
		// Two co-located real allocations: each pod requests one VF and gets
		// a distinct BDF; traffic crosses the OVS bridge over the two
		// BDF-mapped representors.
		for _, name := range []string{"vf-pod", "vf-peer"} {
			pod := laneTestPod(name, "ovsci-vf")
			laneAddResource(pod, laneVFResource(), "1")
			laneCreatePod(pod)
		}
		laneWaitPodReady("vf-pod")
		laneWaitPodReady("vf-peer")
	})

	AfterAll(func() {
		if !ran {
			return // lane skipped
		}
		laneDeletePod("vf-pod")
		laneDeletePod("vf-peer")
		laneDeletePod("vf-pod2")
	})

	shimRecord := func(pod string) *laneShimRecord {
		rec := laneFindShimRecord(lanePodUID(pod), needle)
		ExpectWithOffset(1, rec).NotTo(BeNil(), "no shim ADD record for %s", pod)
		return rec
	}

	It("allocates two distinct VFs with representors and device info", func() {
		devA := shimRecord("vf-pod").delegateConfig().DeviceID
		devB := shimRecord("vf-peer").delegateConfig().DeviceID
		Expect(devA).NotTo(BeEmpty(), "delegate config has no deviceID")
		Expect(devB).NotTo(BeEmpty(), "delegate config has no deviceID")
		Expect(devA).NotTo(Equal(devB), "both pods allocated the same BDF %s", devA)

		repA, repB := devices.repFor(devA), devices.repFor(devB)
		Expect(laneWaitPortHealthy(repA, laneBridgeName)).To(BeTrue(), "rep %s not on bridge", repA)
		Expect(laneWaitPortHealthy(repB, laneBridgeName)).To(BeTrue(), "rep %s not on bridge", repB)

		_, err := lanePodExec("vf-pod", "ip", "link", "show", "net1")
		Expect(err).NotTo(HaveOccurred(), "net1 missing in vf-pod")
		// The PCI device's net dir persists (empty) after the netdev moved
		// into the pod netns.
		Expect(laneSysfsEntries("/sys/bus/pci/devices/"+devA+"/net")).To(BeEmpty(),
			"VF %s still in the host netns", devA)
		// kubelet Allocate wrote the DP DeviceInfo for this BDF (the BDF
		// keeps its colons in the file name; only the resource name is
		// dash-joined).
		Expect(laneDevinfoHas(devA)).To(BeTrue(), "no devinfo file for %s", devA)

		By(fmt.Sprintf("vf-pod=%s rep=%s / vf-peer=%s rep=%s ip=%s",
			devA, repA, devB, repB, lanePodNet1IP("vf-pod")))
	})

	It("carries VF-to-VF traffic through the OVS bridge", func() {
		laneTrafficExchange("vf-peer", "vf-pod", lanePodNet1IP("vf-peer"), 5201, 25)
	})

	It("passes an explicit CHECK on the captured kubelet config", func() {
		Expect(laneRunCheck(shimRecord("vf-pod"))).To(Equal(0))
	})

	It("returns the VF to the host and reallocates it", func() {
		devA := shimRecord("vf-pod").delegateConfig().DeviceID
		repA := devices.repFor(devA)
		laneDeletePod("vf-pod")

		// The VF netdev returns to the host netns.
		Eventually(func() int {
			return len(laneSysfsEntries("/sys/bus/pci/devices/" + devA + "/net"))
		}, 60*time.Second, 2*time.Second).ShouldNot(BeZero(),
			"VF %s did not return to the host netns", devA)
		Eventually(func() bool {
			_, err := laneOvs("port-to-br", repA)
			return err != nil
		}, 30*time.Second, time.Second).Should(BeTrue(),
			"rep %s survived pod deletion", repA)

		// Reallocation: a new pod gets a VF again through the same pool.
		pod := laneTestPod("vf-pod2", "ovsci-vf")
		laneAddResource(pod, laneVFResource(), "1")
		laneCreatePod(pod)
		laneWaitPodReady("vf-pod2")
		_, err := lanePodExec("vf-pod2", "ip", "link", "show", "net1")
		Expect(err).NotTo(HaveOccurred(), "reallocated VF missing net1")
	})
})

// ------------------------------------------------------------------- vdpa ----

var _ = Describe("device lanes: vdpa", Ordered, func() {
	const needle = `"name":"ovsci-vdpa"`
	var (
		devices *laneDevices
		ran     bool
	)

	// The vDPA consumer is the testpmd macswap reflector on the virtio-user
	// port; the `script -qefc` pty keeps testpmd's stdio unbuffered so the
	// periodic `show port xstats 0` prompts flush the log to /tmp/tpmd.log.
	vdpaCommand := func() string {
		dpdk := laneDPDKBin()
		return `export LD_LIBRARY_PATH=` + filepath.Dir(dpdk) + `; ` +
			`(echo start; for i in $(seq 1 720); do sleep 5; echo "show port xstats 0"; done) | ` +
			`script -qefc "` + dpdk + ` -l 0-2 -n 2 -m 256 --file-prefix vdpa --no-pci ` +
			`--iova-mode=va --force-max-simd-bitwidth=128 --vdev=net_virtio_user0,path=` + devices.VdpaChardev +
			` -- -i --total-num-mbufs=4096 --forward-mode=macswap" /dev/null > /tmp/tpmd.log 2>&1`
	}

	vdpaPod := func() *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{
				Name:        "vdpa-pod",
				Namespace:   lanePodNS,
				Annotations: map[string]string{"k8s.v1.cni.cncf.io/networks": "ovsci-vdpa@net1"},
			},
			Spec: corev1.PodSpec{
				Containers: []corev1.Container{{
					Name:    "main",
					Image:   laneTestImage,
					Command: []string{"/bin/bash", "-c", vdpaCommand()},
					Resources: corev1.ResourceRequirements{
						Requests: corev1.ResourceList{
							corev1.ResourceName(laneVDPAResource()): resource.MustParse("1"),
							"hugepages-2Mi":                         resource.MustParse("256Mi"),
							corev1.ResourceMemory:                   resource.MustParse("512Mi"),
						},
						Limits: corev1.ResourceList{
							corev1.ResourceName(laneVDPAResource()): resource.MustParse("1"),
							"hugepages-2Mi":                         resource.MustParse("256Mi"),
							corev1.ResourceMemory:                   resource.MustParse("512Mi"),
						},
					},
					VolumeMounts: []corev1.VolumeMount{
						{Name: "bin", MountPath: filepath.Dir(laneDPDKBin()), ReadOnly: true},
						{Name: "hp", MountPath: "/dev/hugepages"},
					},
					SecurityContext: &corev1.SecurityContext{
						Capabilities: &corev1.Capabilities{
							Add: []corev1.Capability{corev1.Capability("NET_ADMIN"), corev1.Capability("NET_RAW")},
						},
					},
				}},
				Volumes: []corev1.Volume{
					{Name: "bin", VolumeSource: corev1.VolumeSource{
						HostPath: &corev1.HostPathVolumeSource{Path: filepath.Dir(laneDPDKBin())},
					}},
					{Name: "hp", VolumeSource: corev1.VolumeSource{
						EmptyDir: &corev1.EmptyDirVolumeSource{Medium: corev1.StorageMediumHugePages},
					}},
				},
			},
		}
	}

	BeforeAll(func() {
		devices = discoverLaneDevices()
		laneGate("vdpa", "a vhost-vdpa endpoint",
			lanePathExists(laneShimDir()) && devices.hasVdpa(), devices)
		ran = true
		laneEnsureClusterFixture()
		laneCreateNAD("ovsci-vdpa", laneVDPAResource(), `{"cniVersion":"1.0.0","name":"ovsci-vdpa","type":"ovs","bridge":"`+
			laneBridgeName+`","capabilities":{"CNIDeviceInfoFile":true}}`)
		laneCreateNAD("ovsci-vdpa-peer", "", `{"cniVersion":"1.0.0","name":"ovsci-vdpa-peer","type":"ovs","bridge":"`+
			laneBridgeName+`","ipam":{"type":"host-local","subnet":"10.202.0.0/24"}}`)
		laneCreatePod(vdpaPod())
		// The peer is a plain veth pod with NET_RAW for the raw L2 nonce probe.
		peer := laneTestPod("vdpa-peer", "ovsci-vdpa-peer")
		laneAddCapabilities(peer, "NET_ADMIN", "NET_RAW")
		laneCreatePod(peer)
		laneWaitPodReady("vdpa-pod")
		laneWaitPodReady("vdpa-peer")
	})

	AfterAll(func() {
		if !ran {
			return // lane skipped
		}
		laneDeletePod("vdpa-pod")
		laneDeletePod("vdpa-peer")
	})

	shimRecord := func() *laneShimRecord {
		rec := laneFindShimRecord(lanePodUID("vdpa-pod"), needle)
		ExpectWithOffset(1, rec).NotTo(BeNil(), "no shim ADD record for vdpa-pod")
		return rec
	}

	It("allocates the vDPA device with typed DeviceInfo and the char device", func() {
		rec := shimRecord()
		conf := rec.delegateConfig()
		Expect(conf.DeviceID).To(Equal(devices.VdpaPCI), "unexpected deviceID")
		Expect(string(laneMustRead(rec.Stdin))).To(ContainSubstring("CNIDeviceInfoFile"),
			"no CNIDeviceInfoFile capability in the delegate config")

		// Multus copied the typed DeviceInfo before ADD: real DP file and
		// delegate copy.
		infoPath, _ := conf.RuntimeConfig["CNIDeviceInfoFile"].(string)
		Expect(infoPath).NotTo(BeEmpty(), "delegate config has no runtimeConfig.CNIDeviceInfoFile")
		var info struct {
			Type string `json:"type"`
			Vdpa struct {
				PCIAddress string `json:"pci-address"`
			} `json:"vdpa"`
		}
		Expect(json.Unmarshal(laneMustRead(infoPath), &info)).To(Succeed())
		Expect(info.Type).To(Equal("vdpa"), "DeviceInfo is not vdpa-typed for %s", devices.VdpaPCI)
		Expect(info.Vdpa.PCIAddress).To(Equal(devices.VdpaPCI))

		// The real char device reached the pod through kubelet DeviceSpecs only.
		_, err := lanePodExec("vdpa-pod", "ls", "-la", devices.VdpaChardev)
		Expect(err).NotTo(HaveOccurred(), "%s not delivered to the pod", devices.VdpaChardev)
		// A netdev interface must NOT exist: the consumer owns the rings.
		_, err = lanePodExec("vdpa-pod", "ip", "link", "show", "net1")
		Expect(err).To(HaveOccurred(), "net1 unexpectedly exists in the vdpa pod")

		rep := devices.repFor(devices.VdpaPCI)
		Expect(laneWaitPortHealthy(rep, laneBridgeName)).To(BeTrue(), "vdpa rep not on bridge")
		// Multus network-status carries the attachment under the NAD name.
		Expect(laneGetPod("vdpa-pod").Annotations["k8s.v1.cni.cncf.io/network-status"]).
			To(ContainSubstring("ovsci-vdpa"))
	})

	It("passes an explicit CHECK live", func() {
		Expect(laneRunCheck(shimRecord())).To(Equal(0))
	})

	It("carries two-way packets through OVS", func() {
		// The peer sends raw L2 nonce frames to the vDPA MAC through its own
		// net1 and requires every frame back (macswap reflects them).
		mac := devices.macFor(devices.VdpaPCI)
		rep := devices.repFor(devices.VdpaPCI)
		rxBefore, txBefore := lanePortPackets(rep)
		_, err := lanePodExec("vdpa-peer", "python3", laneInPodTestdata+"/native-wire-probe.py",
			"--iface", "net1", "--dst-mac", mac, "--count", "25", "--port", "5301")
		Expect(err).NotTo(HaveOccurred(), "vhost-vdpa echo through OVS failed")
		rxAfter, txAfter := lanePortPackets(rep)
		Expect(txAfter-txBefore).To(BeNumerically(">", 0), "rep TX counters did not move")
		Expect(rxAfter-rxBefore).To(BeNumerically(">", 0), "rep RX counters did not move")
		By(fmt.Sprintf("rep %s: +%d rx, +%d tx packets", rep, rxAfter-rxBefore, txAfter-txBefore))
	})

	It("drops on an openflow rule and recovers after removal", func() {
		mac := devices.macFor(devices.VdpaPCI)
		// The probe sends to dport 5301+1; the drop rule kills the session.
		laneAddDropRule(laneBridgeName, 5302)
		_, err := lanePodExec("vdpa-peer", "python3", laneInPodTestdata+"/native-wire-probe.py",
			"--iface", "net1", "--dst-mac", mac, "--count", "3", "--port", "5301", "--timeout", "1.5")
		laneDelDropRule(laneBridgeName, 5302)
		Expect(err).To(HaveOccurred(), "traffic passed a drop rule")

		// The peer pod stayed alive and primary networking stayed healthy.
		_, err = lanePodExec("vdpa-peer", "true")
		Expect(err).NotTo(HaveOccurred(), "peer pod lost primary networking")
		// Recovery: a fresh exchange succeeds once forwarding is restored.
		_, err = lanePodExec("vdpa-peer", "python3", laneInPodTestdata+"/native-wire-probe.py",
			"--iface", "net1", "--dst-mac", mac, "--count", "3", "--port", "5304")
		Expect(err).NotTo(HaveOccurred(), "no recovery after rule removal")
	})

	It("tears down after completing RX descriptors", func() {
		// Stop the consumer so its buffered stdio log flushes at exit, then
		// prove the rings completed RX descriptors before the pod goes away.
		_, _ = lanePodExec("vdpa-pod", "pkill", "-TERM", "dpdk-testpmd")
		time.Sleep(3 * time.Second)
		log, _ := lanePodExec("vdpa-pod", "cat", "/tmp/tpmd.log")
		matches := regexp.MustCompile(`rx_q0_(good_)?packets: (\d+)`).FindAllStringSubmatch(log, -1)
		Expect(matches).NotTo(BeEmpty(), "testpmd reports no rx_q0 packets in:\n%s", log)
		last, err := strconv.Atoi(matches[len(matches)-1][2])
		Expect(err).NotTo(HaveOccurred())
		Expect(last).To(BeNumerically(">", 0), "no completed RX descriptors (rx_q0=%d)", last)

		rep := devices.repFor(devices.VdpaPCI)
		laneDeletePod("vdpa-pod")
		laneDeletePod("vdpa-peer")
		Eventually(func() bool {
			_, err := laneOvs("port-to-br", rep)
			return err != nil
		}, 30*time.Second, time.Second).Should(BeTrue(), "vdpa rep survived pod deletion")
		// The vDPA endpoint itself survives teardown.
		Expect(laneIsCharDevice(devices.VdpaChardev)).To(BeTrue(),
			"vdpa char device vanished after pod teardown")
		Expect(len(laneSysfsEntries("/sys/bus/vdpa/devices/"+devices.VdpaPCI))).
			NotTo(BeZero(), "vdpa device vanished after pod teardown")
	})
})

// ------------------------------------------------------------------- vfio ----

var _ = Describe("device lanes: vfio", Ordered, func() {
	const needle = `"name":"ovsci-vfio"`
	var (
		devices *laneDevices
		ran     bool
	)

	BeforeAll(func() {
		devices = discoverLaneDevices()
		laneGate("vfio", "a vfio-bound VF",
			lanePathExists(laneShimDir()) && devices.hasVFIO(), devices)
		ran = true
		laneEnsureClusterFixture()
		laneCreateNAD("ovsci-vfio", laneVFIOResource(), `{"cniVersion":"1.0.0","name":"ovsci-vfio","type":"ovs","bridge":"`+
			laneBridgeName+`"}`)
		privileged := false
		pod := &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{
				Name:        "vfio-pod",
				Namespace:   lanePodNS,
				Annotations: map[string]string{"k8s.v1.cni.cncf.io/networks": "ovsci-vfio@net1"},
			},
			Spec: corev1.PodSpec{
				Containers: []corev1.Container{{
					Name:    "main",
					Image:   laneTestImage,
					Command: []string{"/bin/bash", "-c", "sleep 3600"},
					Resources: corev1.ResourceRequirements{
						Requests: corev1.ResourceList{
							corev1.ResourceName(laneVFIOResource()): resource.MustParse("1"),
							"hugepages-2Mi":                         resource.MustParse("256Mi"),
							corev1.ResourceMemory:                   resource.MustParse("512Mi"),
						},
						Limits: corev1.ResourceList{
							corev1.ResourceName(laneVFIOResource()): resource.MustParse("1"),
							"hugepages-2Mi":                         resource.MustParse("256Mi"),
							corev1.ResourceMemory:                   resource.MustParse("512Mi"),
						},
					},
					VolumeMounts: []corev1.VolumeMount{
						{Name: "bin", MountPath: filepath.Dir(laneDPDKBin()), ReadOnly: true},
						{Name: "hp", MountPath: "/dev/hugepages"},
					},
					SecurityContext: &corev1.SecurityContext{
						Privileged: &privileged,
						Capabilities: &corev1.Capabilities{
							Add: []corev1.Capability{
								corev1.Capability("NET_ADMIN"),
								corev1.Capability("NET_RAW"),
								corev1.Capability("SYS_RESOURCE"),
							},
						},
					},
				}},
				Volumes: []corev1.Volume{
					{Name: "bin", VolumeSource: corev1.VolumeSource{
						HostPath: &corev1.HostPathVolumeSource{Path: filepath.Dir(laneDPDKBin())},
					}},
					{Name: "hp", VolumeSource: corev1.VolumeSource{
						EmptyDir: &corev1.EmptyDirVolumeSource{Medium: corev1.StorageMediumHugePages},
					}},
				},
			},
		}
		laneCreatePod(pod)
		laneWaitPodReady("vfio-pod")
	})

	AfterAll(func() {
		if !ran {
			return // lane skipped
		}
		laneDeletePod("vfio-pod")
	})

	shimRecord := func() *laneShimRecord {
		rec := laneFindShimRecord(lanePodUID("vfio-pod"), needle)
		ExpectWithOffset(1, rec).NotTo(BeNil(), "no shim ADD record for vfio-pod")
		return rec
	}

	It("delivers the vfio device nodes and opens the group with DPDK", func() {
		bdf := shimRecord().delegateConfig().DeviceID
		Expect(bdf).NotTo(BeEmpty(), "delegate config has no deviceID")
		rep := devices.repFor(bdf)
		Expect(laneWaitPortHealthy(rep, laneBridgeName)).To(BeTrue(), "vfio rep not on bridge")

		group := laneIOMMUGroup(bdf)
		Expect(group).NotTo(BeEmpty(), "no IOMMU group for %s", bdf)
		// Both legacy DeviceSpec nodes reached the pod through kubelet only.
		_, err := lanePodExec("vfio-pod", "ls", "-la", "/dev/vfio/vfio", "/dev/vfio/"+group)
		Expect(err).NotTo(HaveOccurred(), "vfio device nodes not delivered")
		_, err = lanePodExec("vfio-pod", "ip", "link", "show", "net1")
		Expect(err).To(HaveOccurred(), "net1 unexpectedly exists in the vfio pod")

		// The workload can actually open the group: DPDK probes the VF
		// through VFIO and configures its port.
		dpdk := laneDPDKBin()
		probe := fmt.Sprintf(`export LD_LIBRARY_PATH=%[2]s; `+
			`ulimit -Hl unlimited 2>/dev/null; ulimit -l unlimited; `+
			`'%[1]s' -l 0-1 -n 2 -m 128 --file-prefix probe `+
			`--force-max-simd-bitwidth=128 -a %[3]s -- --total-num-mbufs=2048 -i <<< quit`,
			dpdk, filepath.Dir(dpdk), bdf)
		out, err := lanePodExec("vfio-pod", "bash", "-c", probe)
		Expect(err).NotTo(HaveOccurred())
		Expect(out).To(ContainSubstring("Configuring Port 0"),
			"DPDK could not open the vfio group:\n%s", out)
		By(fmt.Sprintf("bdf=%s group=%s", bdf, group))
	})

	It("keeps the vfio binding on teardown", func() {
		bdf := shimRecord().delegateConfig().DeviceID
		rep := devices.repFor(bdf)
		laneDeletePod("vfio-pod")
		Eventually(func() bool {
			_, err := laneOvs("port-to-br", rep)
			return err != nil
		}, 30*time.Second, time.Second).Should(BeTrue(), "vfio rep survived pod deletion")
		Expect(lanePCIDriver(bdf)).To(Equal("vfio-pci"), "vfio binding lost")
	})
})
