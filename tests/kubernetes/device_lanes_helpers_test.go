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

// Helpers for the Kubernetes device lanes (device_lanes_test.go). The
// lanes are environment agnostic: they run against any cluster that
// provides their fixtures — the QEMU suite guest staged by
// tests/qemu/run.sh, or a bare-metal node with switchdev SR-IOV devices,
// SR-IOV device plugin pools and the CI-only CNI tee shim. The test
// binary must run on the node itself (as root), so node-level
// assertions (OVS, devlink, sysfs) are plain local commands.
//
// Environment knobs (all optional; the defaults fit the QEMU staging):
//
//	MODES               lane selection, comma-separated: veth,kernel-vf,vfio,vdpa
//	                    (unset: every lane runs only when its fixtures exist)
//	LANE_VF_RESOURCE    kernel-netdev VF pool (default ovsci.io/vf-kernel)
//	LANE_VFIO_RESOURCE  vfio VF pool        (default ovsci.io/vf-vfio)
//	LANE_VDPA_RESOURCE  vhost-vdpa VF pool  (default ovsci.io/vf-vdpa)
//	LANE_DPDK_BIN       dpdk-testpmd path   (default /opt/ovsci/bin/dpdk-testpmd)
//	LANE_OVS_BIN        candidate ovs binary (default /opt/cni/bin/ovs.real)
//	LANE_CNI_BIN        kubelet CNI bin dir (default /opt/cni/bin)
//	LANE_SHIM_DIR       CNI tee-shim records (default /var/run/ovsci-cni-calls)
//	LANE_TESTDATA       guest testdata dir   (default /opt/ovsci-tests/testdata)

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	netv1 "github.com/k8snetworkplumbingwg/network-attachment-definition-client/pkg/apis/k8s.cni.cncf.io/v1"
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	laneBridgeName = "ovsci-br-k8s"
	lanePodNS      = "ovsci-pods"
	laneTestImage  = "registry.access.redhat.com/ubi9/ubi"
	// laneInPodTestdata is where laneTestPod mounts the guest testdata
	// directory inside the pods.
	laneInPodTestdata = "/testdata"
)

func laneEnv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func laneVFResource() string   { return laneEnv("LANE_VF_RESOURCE", "ovsci.io/vf-kernel") }
func laneVFIOResource() string { return laneEnv("LANE_VFIO_RESOURCE", "ovsci.io/vf-vfio") }
func laneVDPAResource() string { return laneEnv("LANE_VDPA_RESOURCE", "ovsci.io/vf-vdpa") }
func laneDPDKBin() string      { return laneEnv("LANE_DPDK_BIN", "/opt/ovsci/bin/dpdk-testpmd") }
func laneOvsBin() string       { return laneEnv("LANE_OVS_BIN", "/opt/cni/bin/ovs.real") }
func laneCNIBinDir() string    { return laneEnv("LANE_CNI_BIN", "/opt/cni/bin") }
func laneShimDir() string      { return laneEnv("LANE_SHIM_DIR", "/var/run/ovsci-cni-calls") }
func laneTestdata() string     { return laneEnv("LANE_TESTDATA", "/opt/ovsci-tests/testdata") }

// -------------------------------------------------------------- discovery ----

// laneVF is one SR-IOV VF with its switchdev representor.
type laneVF struct {
	PCI    string
	Rep    string
	Netdev string
	MAC    string
	Driver string
	IsVdpa bool
}

// laneDevices is the pre-allocation snapshot of the node's SR-IOV topology.
type laneDevices struct {
	VFs         []laneVF
	VdpaPCI     string
	VdpaChardev string
}

func (d *laneDevices) repFor(bdf string) string {
	if d == nil {
		return ""
	}
	for _, vf := range d.VFs {
		if vf.PCI == bdf {
			return vf.Rep
		}
	}
	return ""
}

func (d *laneDevices) macFor(bdf string) string {
	if d == nil {
		return ""
	}
	for _, vf := range d.VFs {
		if vf.PCI == bdf {
			return vf.MAC
		}
	}
	return ""
}

func (d *laneDevices) hasKernelVF() bool {
	if d == nil {
		return false
	}
	for _, vf := range d.VFs {
		if vf.Netdev != "" && vf.Rep != "" && !vf.IsVdpa {
			return true
		}
	}
	return false
}

func (d *laneDevices) hasVFIO() bool {
	if d == nil {
		return false
	}
	for _, vf := range d.VFs {
		if vf.Driver == "vfio-pci" && vf.Rep != "" {
			return true
		}
	}
	return false
}

func (d *laneDevices) hasVdpa() bool {
	return d != nil && d.VdpaPCI != "" && d.VdpaChardev != "" &&
		d.repFor(d.VdpaPCI) != "" && d.macFor(d.VdpaPCI) != ""
}

// summary renders the discovered topology for logs and failure messages.
func (d *laneDevices) summary() string {
	if d == nil {
		return "no switchdev VFs discovered"
	}
	var sb strings.Builder
	fmt.Fprintf(&sb, "%d switchdev VFs:", len(d.VFs))
	for _, vf := range d.VFs {
		vdpa := ""
		if vf.IsVdpa {
			vdpa = " [vdpa]"
		}
		fmt.Fprintf(&sb, "\n  %s rep=%s netdev=%s mac=%s driver=%s%s",
			vf.PCI, vf.Rep, vf.Netdev, vf.MAC, vf.Driver, vdpa)
	}
	if d.VdpaPCI != "" {
		fmt.Fprintf(&sb, "\n  vdpa endpoint: pci=%s chardev=%s", d.VdpaPCI, d.VdpaChardev)
	}
	return sb.String()
}

// discoverLaneDevices snapshots the node's SR-IOV topology from devlink and
// sysfs: every switchdev VF with its representor, netdev, MAC, driver and
// vDPA endpoint. devlink is the vendor-neutral interface: it serves the
// pinned mock device of the QEMU guest and real switchdev NICs alike.
// Returns nil when the node has no such devices (e.g. a kind cluster).
func discoverLaneDevices() *laneDevices {
	out, err := laneRunCmd("devlink", "-j", "port", "show")
	if err != nil {
		return nil
	}
	var ports struct {
		Port map[string]struct {
			Flavour string `json:"flavour"`
			Netdev  string `json:"netdev"`
			VFNum   *int   `json:"vfnum"`
		} `json:"port"`
	}
	if json.Unmarshal([]byte(out), &ports) != nil {
		_, _ = fmt.Fprintf(GinkgoWriter, "discovery: cannot parse devlink output: %s\n", out)
		return nil
	}
	devices := &laneDevices{}
	for handle, port := range ports.Port {
		if port.Flavour != "pcivf" || port.Netdev == "" {
			continue
		}
		// handle: pci/<pf-bdf>/<port-index>
		parts := strings.Split(handle, "/")
		if len(parts) != 3 {
			continue
		}
		vfIndex := -1
		if port.VFNum != nil {
			vfIndex = *port.VFNum
		} else if i, err := strconv.Atoi(parts[2]); err == nil {
			vfIndex = i - 1
		}
		if vfIndex < 0 {
			continue
		}
		vfPath, err := filepath.EvalSymlinks(
			fmt.Sprintf("/sys/bus/pci/devices/%s/virtfn%d", parts[1], vfIndex))
		if err != nil {
			continue
		}
		vf := laneVF{
			PCI:    filepath.Base(vfPath),
			Rep:    port.Netdev,
			Driver: lanePCIDriver(filepath.Base(vfPath)),
			IsVdpa: lanePathExists("/sys/bus/vdpa/devices/" + filepath.Base(vfPath)),
		}
		if entries, _ := os.ReadDir(fmt.Sprintf("/sys/bus/pci/devices/%s/net", vf.PCI)); len(entries) > 0 {
			vf.Netdev = entries[0].Name()
			if mac, err := os.ReadFile("/sys/class/net/" + vf.Netdev + "/address"); err == nil {
				vf.MAC = strings.TrimSpace(string(mac))
			}
		}
		if vf.IsVdpa {
			devices.VdpaPCI = vf.PCI
			devices.VdpaChardev = laneVdpaChardev(vf.PCI)
		}
		devices.VFs = append(devices.VFs, vf)
	}
	if len(devices.VFs) == 0 {
		_, _ = fmt.Fprintf(GinkgoWriter, "discovery: no switchdev VFs in devlink output: %s\n", out)
		return nil
	}
	_, _ = fmt.Fprintf(GinkgoWriter, "discovery: %s\n", devices.summary())
	return devices
}

// laneVdpaChardev resolves the /dev/vhost-vdpa-* node of the vDPA device
// through its sysfs major:minor.
func laneVdpaChardev(bdf string) string {
	// The vdpa core exposes the vhost char device as major:minor; devtmpfs
	// links it under /dev/char/. Older kernels lack the attribute, so a
	// missing file must fall through to the node scan instead of failing.
	if dev, err := os.ReadFile("/sys/bus/vdpa/devices/" + bdf + "/dev"); err == nil {
		if node, err := filepath.EvalSymlinks("/dev/char/" + strings.TrimSpace(string(dev))); err == nil {
			return node
		}
	}
	// Fallback: single-endpoint nodes (the common case on a test node).
	if nodes, _ := filepath.Glob("/dev/vhost-vdpa-*"); len(nodes) == 1 {
		return nodes[0]
	}
	return ""
}

// ------------------------------------------------------------------ gates ----

func laneModeOn(mode string) bool {
	modes := os.Getenv("MODES")
	if modes == "" {
		modes = "veth,kernel-vf,vfio,vdpa"
	}
	return strings.Contains(","+modes+",", ","+mode+",")
}

// laneGate guards a lane. With MODES unset, a lane runs only when its
// fixtures exist (a kind cluster runs none of them). With MODES explicitly
// set — the QEMU suite contract — a selected lane fails loudly on missing
// fixtures: nothing converts a missing fixture into a pass.
func laneGate(mode, fixture string, present bool, devices *laneDevices) {
	if !laneModeOn(mode) {
		Skip(fmt.Sprintf("mode %q not selected", mode))
	}
	if present {
		return
	}
	if os.Getenv("MODES") != "" {
		Fail(fmt.Sprintf("mode %q is selected but %s is missing:\n%s",
			mode, fixture, devices.summary()))
	}
	Skip(fmt.Sprintf("%s not present (MODES unset): skipping the %s lane", fixture, mode))
}

// ---------------------------------------------------------- shim records ----

// The CI-only CNI tee shim (installed as the ovs binary) records every
// kubelet CNI call as <ts>-<pid>-<cmd>-<cid>-<ifname>.{stdin,env,stdout}
// and execs the unchanged candidate binary. It is what lets the lanes
// assert allocation correlation against the exact kubelet traffic.
type laneShimRecord struct {
	Stdin  string
	Env    string
	Stdout string
}

// laneFindShimRecord returns the latest ADD record for <podUID> whose
// delegate stdin contains <needle>, or nil.
func laneFindShimRecord(podUID, needle string) *laneShimRecord {
	entries, err := os.ReadDir(laneShimDir())
	if err != nil {
		return nil
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	// Names are nanosecond-timestamp prefixed: newest first.
	sort.Sort(sort.Reverse(sort.StringSlice(names)))
	for _, name := range names {
		if !strings.HasSuffix(name, ".stdin") || !strings.Contains(name, "-ADD-") {
			continue
		}
		stdinPath := filepath.Join(laneShimDir(), name)
		stdin, err := os.ReadFile(stdinPath)
		if err != nil || !strings.Contains(string(stdin), needle) {
			continue
		}
		env, err := os.ReadFile(strings.TrimSuffix(stdinPath, ".stdin") + ".env")
		if err != nil || !strings.Contains(string(env), podUID) {
			continue
		}
		return &laneShimRecord{
			Stdin:  stdinPath,
			Env:    strings.TrimSuffix(stdinPath, ".stdin") + ".env",
			Stdout: strings.TrimSuffix(stdinPath, ".stdin") + ".stdout",
		}
	}
	return nil
}

func (rec *laneShimRecord) envValue(key string) string {
	data, err := os.ReadFile(rec.Env)
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		if v, ok := strings.CutPrefix(line, key+"="); ok {
			return strings.TrimRight(v, "\r")
		}
	}
	return ""
}

// laneDelegateConfig is the delegate config kubelet/Multus piped into ADD.
type laneDelegateConfig struct {
	DeviceID      string         `json:"deviceID"`
	RuntimeConfig map[string]any `json:"runtimeConfig"`
}

func (rec *laneShimRecord) delegateConfig() laneDelegateConfig {
	data := laneMustRead(rec.Stdin)
	var conf laneDelegateConfig
	Expect(json.Unmarshal(data, &conf)).To(Succeed(), "delegate config: %s", data)
	return conf
}

type laneCNIResult struct {
	Interfaces []struct {
		Name string `json:"name"`
	} `json:"interfaces"`
}

func (rec *laneShimRecord) addResult() laneCNIResult {
	data := laneMustRead(rec.Stdout)
	var result laneCNIResult
	Expect(json.Unmarshal(data, &result)).To(Succeed(), "ADD result: %s", data)
	return result
}

// laneRunCheck re-invokes CHECK on the candidate binary against the exact
// delegate config and ADD result kubelet used (config + prevResult merged
// with jq, like the direct-CNI suite's CHECK proof).
func laneRunCheck(rec *laneShimRecord) int {
	merged, err := os.CreateTemp("", "lane-check-*.json")
	Expect(err).NotTo(HaveOccurred())
	defer os.Remove(merged.Name())

	jq := exec.Command("jq", "-c", "--slurpfile", "add", rec.Stdout,
		"del(.prevResult) + {prevResult: $add[0]}", rec.Stdin)
	jq.Stdout = merged
	jq.Stderr = GinkgoWriter
	Expect(jq.Run()).To(Succeed(), "jq could not merge the captured config and ADD result")

	cmd := exec.Command(laneOvsBin())
	cmd.Env = append(os.Environ(),
		"CNI_COMMAND=CHECK",
		"CNI_CONTAINERID="+rec.envValue("CNI_CONTAINERID"),
		"CNI_NETNS="+rec.envValue("CNI_NETNS"),
		"CNI_IFNAME="+rec.envValue("CNI_IFNAME"),
		"CNI_PATH="+laneCNIBinDir(),
		"CNI_ARGS=")
	stdin, err := os.Open(merged.Name())
	Expect(err).NotTo(HaveOccurred())
	defer stdin.Close()
	cmd.Stdin = stdin
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		_, _ = fmt.Fprintf(GinkgoWriter, "CHECK stderr: %s\n", stderr.String())
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return exit.ExitCode()
		}
		Fail(fmt.Sprintf("CHECK invocation failed to run: %v", err))
	}
	return 0
}

// --------------------------------------------------------------- commands ----

func laneRunCmd(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	if err != nil {
		_, _ = fmt.Fprintf(GinkgoWriter, "%s %s\n  error: %v\n  stderr: %s\n",
			name, strings.Join(args, " "), err, stderr.String())
	}
	return stdout.String(), err
}

// lanePodExec runs a command in a lane pod. kubectl propagates the command's
// exit code, which the drop-control proof relies on.
func lanePodExec(pod string, args ...string) (string, error) {
	return laneRunCmd("kubectl", append([]string{"-n", lanePodNS, "exec", pod, "--"}, args...)...)
}

func laneStartListener(pod string, args ...string) *exec.Cmd {
	cmd := exec.Command("kubectl", append([]string{"-n", lanePodNS, "exec", pod, "--"}, args...)...)
	cmd.Stdout, cmd.Stderr = GinkgoWriter, GinkgoWriter
	Expect(cmd.Start()).To(Succeed())
	return cmd
}

func laneOvs(args ...string) (string, error) {
	out, err := laneRunCmd("ovs-vsctl", append([]string{"--timeout=5"}, args...)...)
	// Single-line ovs-vsctl values: compare against constants reliably.
	return strings.TrimSpace(out), err
}

func lanePortOnBridge(port, bridge string) bool {
	br, err := laneOvs("port-to-br", port)
	return err == nil && br == bridge
}

var laneOfportRe = regexp.MustCompile(`^[0-9]+$`)

// laneWaitPortHealthy waits until the port is on the bridge, has a valid
// ofport and no Interface error.
func laneWaitPortHealthy(port, bridge string) bool {
	return Eventually(func() bool {
		if !lanePortOnBridge(port, bridge) {
			return false
		}
		ofport, errOfport := laneOvs("--if-exists", "get", "interface", port, "ofport")
		errState, errErr := laneOvs("--if-exists", "get", "interface", port, "error")
		// An unassigned ofport prints as "[]"; only a numeric ofport is
		// healthy.
		return errOfport == nil && errErr == nil && laneOfportRe.MatchString(ofport) &&
			(errState == "[]" || errState == "")
	}, 30*time.Second, 500*time.Millisecond).Should(BeTrue(),
		"port %s should become healthy on bridge %s", port, bridge)
}

func laneAddDropRule(bridge string, udpPort int) {
	_, err := laneRunCmd("ovs-ofctl", "add-flow", bridge,
		fmt.Sprintf("table=0,udp,tp_dst=%d,actions=drop", udpPort))
	Expect(err).NotTo(HaveOccurred())
}

func laneDelDropRule(bridge string, udpPort int) {
	_, err := laneRunCmd("ovs-ofctl", "del-flows", bridge,
		fmt.Sprintf("udp,tp_dst=%d", udpPort))
	Expect(err).NotTo(HaveOccurred())
}

// ----------------------------------------------------------------- cluster ----

func laneEnsureClusterFixture() {
	_, err := clusterApi.Clientset.CoreV1().Namespaces().Create(context.TODO(),
		&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: lanePodNS}}, metav1.CreateOptions{})
	if err != nil && !apierrors.IsAlreadyExists(err) {
		Expect(err).NotTo(HaveOccurred(), "should create namespace %s", lanePodNS)
	}
	_, _ = laneOvs("--may-exist", "add-br", laneBridgeName)
	_, err = laneRunCmd("ip", "link", "set", "dev", laneBridgeName, "up")
	Expect(err).NotTo(HaveOccurred())
}

func laneCreateNAD(name, resourceName, config string) {
	nad := &netv1.NetworkAttachmentDefinition{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: lanePodNS},
		Spec:       netv1.NetworkAttachmentDefinitionSpec{Config: config},
	}
	if resourceName != "" {
		nad.Annotations = map[string]string{"k8s.v1.cni.cncf.io/resourceName": resourceName}
	}
	_, err := clusterApi.NetClient.NetworkAttachmentDefinitions(lanePodNS).
		Create(context.TODO(), nad, metav1.CreateOptions{})
	if err != nil && !apierrors.IsAlreadyExists(err) {
		Expect(err).NotTo(HaveOccurred(), "should create NAD %s", name)
	}
}

// laneTestPod returns the standard lane pod: a common test image, a sleep
// command, the guest testdata mount and the <nad>@net1 annotation.
func laneTestPod(name, nad string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:        name,
			Namespace:   lanePodNS,
			Annotations: map[string]string{"k8s.v1.cni.cncf.io/networks": nad + "@net1"},
		},
		Spec: corev1.PodSpec{
			Containers: []corev1.Container{{
				Name:         "main",
				Image:        laneTestImage,
				Command:      []string{"sleep", "3600"},
				VolumeMounts: []corev1.VolumeMount{{Name: "t", MountPath: "/testdata"}},
			}},
			Volumes: []corev1.Volume{{
				Name: "t",
				VolumeSource: corev1.VolumeSource{
					HostPath: &corev1.HostPathVolumeSource{Path: laneTestdata()},
				},
			}},
		},
	}
}

func laneAddResource(pod *corev1.Pod, name, amount string) {
	quantity := resource.MustParse(amount)
	res := corev1.ResourceList{corev1.ResourceName(name): quantity}
	pod.Spec.Containers[0].Resources.Requests = res
	pod.Spec.Containers[0].Resources.Limits = res
}

func laneAddCapabilities(pod *corev1.Pod, caps ...string) {
	added := make([]corev1.Capability, 0, len(caps))
	for _, c := range caps {
		added = append(added, corev1.Capability(c))
	}
	pod.Spec.Containers[0].SecurityContext = &corev1.SecurityContext{
		Capabilities: &corev1.Capabilities{Add: added},
	}
}

func laneCreatePod(pod *corev1.Pod) {
	_, err := clusterApi.Clientset.CoreV1().Pods(lanePodNS).Create(context.TODO(), pod, metav1.CreateOptions{})
	Expect(err).NotTo(HaveOccurred(), "should create pod %s", pod.Name)
}

func laneGetPod(name string) *corev1.Pod {
	pod, err := clusterApi.Clientset.CoreV1().Pods(lanePodNS).Get(context.TODO(), name, metav1.GetOptions{})
	Expect(err).NotTo(HaveOccurred(), "should get pod %s", name)
	return pod
}

func lanePodUID(name string) string {
	return string(laneGetPod(name).UID)
}

func laneWaitPodReady(name string) {
	Eventually(func() string {
		pod, err := clusterApi.Clientset.CoreV1().Pods(lanePodNS).Get(context.TODO(), name, metav1.GetOptions{})
		if err != nil {
			return err.Error()
		}
		if len(pod.Status.ContainerStatuses) == 0 {
			return "no container statuses yet"
		}
		for _, cs := range pod.Status.ContainerStatuses {
			if !cs.Ready {
				return fmt.Sprintf("container %s not ready: %s", cs.Name, cs.State.String())
			}
		}
		return ""
	}, 5*time.Minute, 2*time.Second).Should(BeEmpty(), "pod %s should become ready", name)
}

func laneDeletePod(name string) {
	_ = clusterApi.Clientset.CoreV1().Pods(lanePodNS).Delete(context.TODO(), name, metav1.DeleteOptions{})
	Eventually(func() bool {
		_, err := clusterApi.Clientset.CoreV1().Pods(lanePodNS).Get(context.TODO(), name, metav1.GetOptions{})
		return apierrors.IsNotFound(err)
	}, 3*time.Minute, 2*time.Second).Should(BeTrue(), "pod %s should be deleted", name)
}

// ------------------------------------------------------------------- guest ----

var laneNet1IPRe = regexp.MustCompile(`inet ([0-9.]+)`)

func lanePodNet1IP(pod string) string {
	out, err := lanePodExec(pod, "ip", "-o", "-4", "addr", "show", "net1")
	Expect(err).NotTo(HaveOccurred(), "pod %s has no net1 address", pod)
	match := laneNet1IPRe.FindStringSubmatch(out)
	Expect(match).NotTo(BeNil(), "no inet address in %q", out)
	return match[1]
}

// laneTrafficExchange mirrors the lanes' nonce proof: a packet-echo listener
// comes up in the destination pod, then the driver requires every datagram
// to come back with its payload intact (packet-echo exits non-zero on loss).
func laneTrafficExchange(dstPod, srcPod, targetIP string, port, count int) {
	listener := laneStartListener(dstPod, "python3", laneInPodTestdata+"/packet-echo.py",
		"--listen", strconv.Itoa(port), "--port", strconv.Itoa(port))
	defer func() {
		_ = listener.Process.Kill()
		_ = listener.Wait()
	}()
	time.Sleep(time.Second)
	out, err := lanePodExec(srcPod, "python3", laneInPodTestdata+"/packet-echo.py",
		"--target", targetIP, "--port", strconv.Itoa(port),
		"--count", strconv.Itoa(count), "--report", "/tmp/traffic-report.json")
	_, _ = fmt.Fprintf(GinkgoWriter, "traffic driver (%s -> %s:%d): %s\n", srcPod, targetIP, port, out)
	Expect(err).NotTo(HaveOccurred(), "nonce exchange %s -> %s:%d failed", srcPod, targetIP, port)
}

// lanePortPackets reads a representor's packet counters from sysfs.
func lanePortPackets(iface string) (rx, tx int64) {
	readStat := func(name string) int64 {
		data, err := os.ReadFile(fmt.Sprintf("/sys/class/net/%s/statistics/%s", iface, name))
		if err != nil {
			return 0
		}
		v, _ := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
		return v
	}
	return readStat("rx_packets"), readStat("tx_packets")
}

// lanePCIDriver returns the driver bound to the PCI device, or "".
func lanePCIDriver(bdf string) string {
	link, err := filepath.EvalSymlinks(fmt.Sprintf("/sys/bus/pci/devices/%s/driver", bdf))
	if err != nil {
		return ""
	}
	return filepath.Base(link)
}

// laneIOMMUGroup returns the IOMMU group number of the PCI device, or "".
func laneIOMMUGroup(bdf string) string {
	link, err := filepath.EvalSymlinks(fmt.Sprintf("/sys/bus/pci/devices/%s/iommu_group", bdf))
	if err != nil {
		return ""
	}
	return filepath.Base(link)
}

func laneSysfsEntries(path string) []os.DirEntry {
	entries, _ := os.ReadDir(path)
	return entries
}

func lanePathExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// laneDevinfoHas reports whether kubelet wrote the DP DeviceInfo file for
// the BDF (the BDF keeps its colons in the file name).
func laneDevinfoHas(bdf string) bool {
	entries, err := os.ReadDir("/var/run/k8s.cni.cncf.io/devinfo/dp")
	if err != nil {
		return false
	}
	for _, e := range entries {
		if strings.Contains(e.Name(), bdf) {
			return true
		}
	}
	return false
}

func laneIsCharDevice(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}

func laneMustRead(path string) []byte {
	data, err := os.ReadFile(path)
	Expect(err).NotTo(HaveOccurred(), "should read %s", path)
	return data
}
