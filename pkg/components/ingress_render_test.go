package components

import (
	"reflect"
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

func TestIngressRenderSecurityConfiguration(t *testing.T) {
	deployment := renderIngressTestDeployment(t, `
ingress:
  certificateSecret: router-certs-custom
  routeAdmissionPolicy:
    wildcardPolicy: WildcardsAllowed
  clientTLS:
    allowedSubjectPatterns: ["route-custom.apps.example.com"]
    clientCertificatePolicy: Required
    clientCA:
      name: router-ca-certs-custom
  tlsSecurityProfile:
    type: Custom
    custom:
      Ciphers:
      - ECDHE-RSA-AES256-GCM-SHA384
      - DHE-RSA-AES256-GCM-SHA384
      - TLS_CHACHA20_POLY1305_SHA256
      MinTLSVersion: VersionTLS13
`)
	router := ingressTestRouter(t, deployment)
	assertIngressTestEnv(t, router, map[string]string{
		"ROUTER_ALLOW_WILDCARD_ROUTES":  "true",
		"ROUTER_MUTUAL_TLS_AUTH":        "required",
		"ROUTER_MUTUAL_TLS_AUTH_CA":     "/etc/pki/tls/client-ca/" + clientCABundleFilename,
		"ROUTER_CIPHERS":                "ECDHE-RSA-AES256-GCM-SHA384:DHE-RSA-AES256-GCM-SHA384",
		"ROUTER_CIPHERSUITES":           "TLS_CHACHA20_POLY1305_SHA256",
		"SSL_MIN_VERSION":               "TLSv1.3",
		"ROUTER_MUTUAL_TLS_AUTH_FILTER": "(?:route-custom.apps.example.com)",
	})
	for _, want := range []corev1.VolumeMount{
		{Name: "default-certificate", MountPath: "/etc/pki/tls/private", ReadOnly: true},
		{Name: "router-ca-certs-custom", MountPath: "/etc/pki/tls/client-ca", ReadOnly: true},
	} {
		found := false
		for _, mount := range router.VolumeMounts {
			if reflect.DeepEqual(mount, want) {
				found = true
			}
		}
		if !found {
			t.Errorf("missing volume mount %+v", want)
		}
	}
	certificateFound, clientCAFound := false, false
	for _, volume := range deployment.Spec.Template.Spec.Volumes {
		switch volume.Name {
		case "default-certificate":
			certificateFound = true
			if volume.Secret == nil || volume.Secret.SecretName != "router-certs-custom" {
				t.Errorf("certificate volume = %+v, want secret router-certs-custom", volume)
			}
		case "router-ca-certs-custom":
			clientCAFound = true
			ca := volume.ConfigMap
			if ca == nil || ca.Name != "router-ca-certs-custom" {
				t.Errorf("client CA volume = %+v, want configmap router-ca-certs-custom", volume)
				continue
			}
			if ca.Optional == nil || *ca.Optional {
				t.Error("client CA configmap must be required")
			}
			if len(ca.Items) != 1 || ca.Items[0].Key != clientCABundleFilename || ca.Items[0].Path != clientCABundleFilename {
				t.Errorf("client CA items = %+v, want %s key and path", ca.Items, clientCABundleFilename)
			}
		}
	}
	if !certificateFound || !clientCAFound {
		t.Errorf("missing security volumes: certificate found=%t, client CA found=%t", certificateFound, clientCAFound)
	}
}

func TestIngressRenderAccessLoggingConfigurationSyslog(t *testing.T) {
	deployment := renderIngressTestDeployment(t, `
ingress:
  accessLogging:
    status: Enabled
    destination:
      type: Syslog
      syslog:
        address: 1.2.3.4
        port: 9000
        facility: local7
        maxLength: 1000
`)
	assertIngressTestEnv(t, ingressTestRouter(t, deployment), map[string]string{
		"ROUTER_SYSLOG_ADDRESS": "1.2.3.4:9000",
		"ROUTER_LOG_LEVEL":      "info",
		"ROUTER_LOG_MAX_LENGTH": "1000",
		"ROUTER_LOG_FACILITY":   "local7",
	})
}

// OCP-80510: Old And Intermediate TLS Profiles.
func TestIngressRenderOldAndIntermediateTLSProfiles(t *testing.T) {
	const intermediateCiphers = "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305"
	const oldCiphers = intermediateCiphers + ":ECDHE-ECDSA-AES128-SHA256:ECDHE-RSA-AES128-SHA256:ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES128-SHA:ECDHE-ECDSA-AES256-SHA384:ECDHE-RSA-AES256-SHA384:ECDHE-ECDSA-AES256-SHA:ECDHE-RSA-AES256-SHA:AES128-GCM-SHA256:AES256-GCM-SHA384:AES128-SHA256:AES256-SHA256:AES128-SHA:AES256-SHA:DES-CBC3-SHA"
	for _, tc := range []struct {
		name       string
		dropin     string
		minVersion string
		ciphers    string
	}{
		{name: "default Intermediate", minVersion: "TLSv1.2", ciphers: intermediateCiphers},
		{
			name: "Old",
			dropin: `
ingress:
  tlsSecurityProfile:
    old: {}
    type: Old
`,
			// HAProxy does not support TLS 1.0; production maps Old to TLS 1.1.
			minVersion: "TLSv1.1",
			ciphers:    oldCiphers,
		},
		{
			name: "Intermediate",
			dropin: `
ingress:
  tlsSecurityProfile:
    intermediate: {}
    type: Intermediate
`,
			minVersion: "TLSv1.2",
			ciphers:    intermediateCiphers,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			deployment := renderIngressTestDeployment(t, tc.dropin)
			assertIngressTestEnv(t, ingressTestRouter(t, deployment), map[string]string{
				"SSL_MIN_VERSION":     tc.minVersion,
				"ROUTER_CIPHERS":      tc.ciphers,
				"ROUTER_CIPHERSUITES": "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256",
			})
		})
	}
}

// OCP-80514: Modern And Custom TLS Profiles.
func TestIngressRenderModernAndCustomTLSProfiles(t *testing.T) {
	for _, tc := range []struct {
		name       string
		dropin     string
		minVersion string
		ciphers    string
		suites     string
	}{
		{
			name: "Modern",
			dropin: `
ingress:
  tlsSecurityProfile:
    modern: {}
    type: Modern
`,
			minVersion: "TLSv1.3",
			suites:     "TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256",
		},
		{
			name: "Custom",
			dropin: `
ingress:
  tlsSecurityProfile:
    custom:
      ciphers:
      - DHE-RSA-AES256-GCM-SHA384
      - ECDHE-ECDSA-AES256-GCM-SHA384
      minTLSVersion: VersionTLS12
    type: Custom
`,
			minVersion: "TLSv1.2",
			ciphers:    "DHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			deployment := renderIngressTestDeployment(t, tc.dropin)
			assertIngressTestEnv(t, ingressTestRouter(t, deployment), map[string]string{
				"SSL_MIN_VERSION":     tc.minVersion,
				"ROUTER_CIPHERS":      tc.ciphers,
				"ROUTER_CIPHERSUITES": tc.suites,
			})
		})
	}
}

// OCP-84260: Negative Logging Config Validation.
func TestIngressRenderAccessLoggingCookiesWithoutStatus(t *testing.T) {
	deployment := renderIngressTestDeployment(t, `
ingress:
  accessLogging:
    httpCaptureCookies:
    - matchType: Prefix
      maxLength: 100
      namePrefix: foo
`)
	// The original live test required the Deployment generation to stay unchanged.
	// Compare the whole rendered Deployment, including sidecars and volumes.
	if !reflect.DeepEqual(deployment, renderIngressTestDeployment(t)) {
		t.Error("capture cookies without Enabled status changed the rendered Deployment")
	}
}
