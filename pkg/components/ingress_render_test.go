package components

import (
	"testing"

	embedded "github.com/openshift/microshift/assets"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/yaml"
)

func renderIngressTestDeployment(t *testing.T, dropins ...string) *appsv1.Deployment {
	t.Helper()
	cfg := loadComponentTestConfig(t, dropins...)
	params, err := generateIngressParams(cfg, false)
	if err != nil {
		t.Fatal(err)
	}
	template, err := embedded.Asset("components/openshift-router/deployment.yaml")
	if err != nil {
		t.Fatal(err)
	}
	rendered, err := renderTemplate(template, renderParamsFromConfig(cfg, params))
	if err != nil {
		t.Fatal(err)
	}
	deployment := &appsv1.Deployment{}
	if err := yaml.UnmarshalStrict(rendered, deployment); err != nil {
		t.Fatal(err)
	}
	return deployment
}

func ingressTestRouter(t *testing.T, deployment *appsv1.Deployment) *corev1.Container {
	t.Helper()
	for i := range deployment.Spec.Template.Spec.Containers {
		if deployment.Spec.Template.Spec.Containers[i].Name == "router" {
			return &deployment.Spec.Template.Spec.Containers[i]
		}
	}
	t.Fatal("rendered deployment has no router container")
	return nil
}

func assertIngressTestEnv(t *testing.T, router *corev1.Container, expected map[string]string) {
	t.Helper()
	for name, want := range expected {
		count := 0
		for _, env := range router.Env {
			if env.Name != name {
				continue
			}
			count++
			if env.ValueFrom != nil || env.Value != want {
				t.Errorf("%s = %+v, want literal %q", name, env, want)
			}
		}
		if count != 1 {
			t.Errorf("%s occurs %d times, want exactly once", name, count)
		}
	}
}

func TestIngressRenderTuningConfiguration(t *testing.T) {
	deployment := renderIngressTestDeployment(t, `
ingress:
  defaultHTTPVersion: 2
  forwardedHeaderPolicy: Never
  httpEmptyRequestsPolicy: Ignore
  logEmptyRequests: Ignore
  httpCompression:
    mimeTypes:
    - "text/html"
    - "application/*"
  tuningOptions:
    headerBufferBytes: 5556
    headerBufferMaxRewriteBytes: 8000
    healthCheckInterval: 4s
    clientTimeout: 20s
    clientFinTimeout: 1.5s
    serverTimeout: 40s
    serverFinTimeout: 2s
    tunnelTimeout: 1h30m0s
    tlsInspectDelay: 6s
    threadCount: 3
    maxConnections: 60000
`)
	assertIngressTestEnv(t, ingressTestRouter(t, deployment), map[string]string{
		"ROUTER_BUF_SIZE":                   "5556",
		"ROUTER_MAX_REWRITE_SIZE":           "8000",
		"ROUTER_BACKEND_CHECK_INTERVAL":     "4s",
		"ROUTER_DEFAULT_CLIENT_TIMEOUT":     "20s",
		"ROUTER_CLIENT_FIN_TIMEOUT":         "1500ms",
		"ROUTER_DEFAULT_SERVER_TIMEOUT":     "40s",
		"ROUTER_DEFAULT_SERVER_FIN_TIMEOUT": "2s",
		"ROUTER_DEFAULT_TUNNEL_TIMEOUT":     "90m",
		"ROUTER_INSPECT_DELAY":              "6s",
		"ROUTER_THREADS":                    "3",
		"ROUTER_MAX_CONNECTIONS":            "60000",
		"ROUTER_SET_FORWARDED_HEADERS":      "Never",
		"ROUTER_HTTP_IGNORE_PROBES":         "true",
		"ROUTER_DONT_LOG_NULL":              "true",
		"ROUTER_ENABLE_COMPRESSION":         "true",
		"ROUTER_COMPRESSION_MIME":           "text/html application/*",
		"ROUTER_DISABLE_HTTP2":              "false",
	})
}
