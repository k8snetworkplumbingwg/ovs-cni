// Copyright 2018 Red Hat, Inc.
// Copyright 2014 CNI authors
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

import (
	"flag"
	"os"
	"testing"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	clusterapi "github.com/k8snetworkplumbingwg/ovs-cni/tests/kubernetes/cluster"
)

var kubeconfig *string
var clusterApi *clusterapi.ClusterAPI

func TestPlugin(t *testing.T) {
	RegisterFailHandler(Fail)
	RunSpecs(t, "Plugin Suite")
}

var _ = BeforeSuite(func() {
	flag.Parse()

	// Change to root directory some test expect that. On the QEMU guest the
	// suite runs on the node itself (OVS_NODE_EXEC=local) and there is no
	// repository checkout to change into.
	if os.Getenv("OVS_NODE_EXEC") != "local" {
		err := os.Chdir("../../")
		Expect(err).NotTo(HaveOccurred())
	}

	clusterApi = clusterapi.NewClusterAPI(*kubeconfig)
	clusterApi.CleanupTestNamespaces()
})

var _ = AfterSuite(func() {
	clusterApi.DeleteTestNamespacesAsync()
})

func init() {
	kubeconfig = flag.String("kubeconfig", "", "absolute path to the kubeconfig file")
}
