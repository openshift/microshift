package components

import (
	"reflect"
	"testing"

	embedded "github.com/openshift/microshift/assets"
	"github.com/openshift/microshift/pkg/config"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	"sigs.k8s.io/yaml"
)

func renderDNSTestDaemonSet(t *testing.T, cfg *config.Config) *appsv1.DaemonSet {
	t.Helper()
	template, err := embedded.Asset("components/openshift-dns/dns/daemonset.yaml")
	if err != nil {
		t.Fatal(err)
	}
	rendered, err := renderTemplate(template, renderParamsFromConfig(cfg, generateDNSParams(cfg)))
	if err != nil {
		t.Fatal(err)
	}
	daemonSet := &appsv1.DaemonSet{}
	if err := yaml.UnmarshalStrict(rendered, daemonSet); err != nil {
		t.Fatal(err)
	}
	return daemonSet
}

func assertDNSTestResources(t *testing.T, daemonSet *appsv1.DaemonSet, cpu, memory, cpuLimit, memoryLimit string) {
	t.Helper()
	want := corev1.ResourceRequirements{
		Requests: corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse(cpu),
			corev1.ResourceMemory: resource.MustParse(memory),
		},
	}
	if cpuLimit != "" || memoryLimit != "" {
		want.Limits = corev1.ResourceList{
			corev1.ResourceCPU:    resource.MustParse(cpuLimit),
			corev1.ResourceMemory: resource.MustParse(memoryLimit),
		}
	}
	for _, container := range daemonSet.Spec.Template.Spec.Containers {
		if container.Name == "dns" {
			if !reflect.DeepEqual(container.Resources, want) {
				t.Fatalf("DNS resources = %#v, want %#v", container.Resources, want)
			}
			return
		}
	}
	t.Fatal("rendered DaemonSet has no dns container")
}

func TestDNSRenderDefaultResources(t *testing.T) {
	assertDNSTestResources(t, renderDNSTestDaemonSet(t, loadComponentTestConfig(t)), "50m", "70Mi", "", "")
}

func TestDNSRenderCustomResourcesWithRequestsAndLimits(t *testing.T) {
	cfg := loadComponentTestConfig(t, `
dns:
  resources:
    requests:
      cpu: 100m
      memory: 150Mi
    limits:
      cpu: 200m
      memory: 256Mi
`)
	assertDNSTestResources(t, renderDNSTestDaemonSet(t, cfg), "100m", "150Mi", "200m", "256Mi")
}

func TestDNSRenderRequestsOnlyWithoutLimits(t *testing.T) {
	cfg := loadComponentTestConfig(t, `
dns:
  resources:
    requests:
      cpu: 100m
      memory: 150Mi
`)
	assertDNSTestResources(t, renderDNSTestDaemonSet(t, cfg), "100m", "150Mi", "", "")
}

func TestDNSRenderPartialRequestsPreservesDefaults(t *testing.T) {
	cfg := loadComponentTestConfig(t, `
dns:
  resources:
    requests:
      cpu: 100m
`)
	assertDNSTestResources(t, renderDNSTestDaemonSet(t, cfg), "100m", "70Mi", "", "")
}

func TestDNSRenderLimitsOnlyPreservesDefaultRequests(t *testing.T) {
	cfg := loadComponentTestConfig(t, `
dns:
  resources:
    limits:
      cpu: 200m
      memory: 256Mi
`)
	assertDNSTestResources(t, renderDNSTestDaemonSet(t, cfg), "50m", "70Mi", "200m", "256Mi")
}
