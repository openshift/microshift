/*
Copyright © 2021 MicroShift Contributors

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

	http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/
package controllers

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"go.etcd.io/etcd/client/pkg/v3/transport"
	clientv3 "go.etcd.io/etcd/client/v3"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/sets"
	"k8s.io/apimachinery/pkg/util/wait"
	coreclient "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/client-go/tools/clientcmd"
	"k8s.io/klog/v2"
	kubeapiserver "k8s.io/kubernetes/cmd/kube-apiserver/app"
	hostassignmentv1 "k8s.io/kubernetes/openshift-kube-apiserver/admission/route/apis/hostassignment/v1"
	"sigs.k8s.io/yaml"

	configv1 "github.com/openshift/api/config/v1"
	kubecontrolplanev1 "github.com/openshift/api/kubecontrolplane/v1"
	"github.com/openshift/library-go/pkg/operator/resource/resourcemerge"

	embedded "github.com/openshift/microshift/assets"
	"github.com/openshift/microshift/pkg/config"
	"github.com/openshift/microshift/pkg/config/apiserver"
	"github.com/openshift/microshift/pkg/util"
	"github.com/openshift/microshift/pkg/util/cryptomaterial"
)

const (
	kubeAPIStartupTimeout = 60 * time.Second
)

var (
	baseKubeAPIServerConfigs = [][]byte{
		// todo: a nice way to generate the baseline kas config for microshift
		embedded.MustAsset("controllers/kube-apiserver/defaultconfig.yaml"),
		embedded.MustAsset("controllers/kube-apiserver/config-overrides.yaml"),
	}
)
var fixedTLSProfile *configv1.TLSProfileSpec

func init() {
	var ok bool
	fixedTLSProfile, ok = configv1.TLSProfiles[configv1.TLSProfileIntermediateType]
	if !ok {
		panic("lookup of intermediate tls profile failed")
	}
}

type KubeAPIServer struct {
	kasConfigBytes   []byte
	verbosity        int
	configuration    *config.Config
	advertiseAddress string
}

func NewKubeAPIServer(cfg *config.Config) *KubeAPIServer {
	return &KubeAPIServer{configuration: cfg}
}

func (s *KubeAPIServer) Name() string           { return "kube-apiserver" }
func (s *KubeAPIServer) Dependencies() []string { return []string{"etcd", "network-configuration"} }

func (s *KubeAPIServer) configure(ctx context.Context, cfg *config.Config) error {
	s.verbosity = cfg.GetVerbosity()

	certsDir := cryptomaterial.CertsDirectory(config.DataDir)
	kubeCSRSignerDir := cryptomaterial.CSRSignerCertDir(certsDir)
	kubeletClientDir := cryptomaterial.KubeAPIServerToKubeletClientCertDir(certsDir)
	clientCABundlePath := cryptomaterial.TotalClientCABundlePath(certsDir)
	aggregatorCAPath := cryptomaterial.CACertPath(cryptomaterial.AggregatorSignerDir(certsDir))
	aggregatorClientCertDir := cryptomaterial.AggregatorClientCertDir(certsDir)
	etcdClientCertDir := cryptomaterial.EtcdAPIServerClientCertDir(certsDir)
	serviceNetworkServingCertDir := cryptomaterial.KubeAPIServerServiceNetworkServingCertDir(certsDir)
	servingCert := cryptomaterial.ServingCertPath(serviceNetworkServingCertDir)
	servingKey := cryptomaterial.ServingKeyPath(serviceNetworkServingCertDir)

	if err := s.configureAuditPolicy(cfg); err != nil {
		return fmt.Errorf("failed to configure kube-apiserver audit policy: %w", err)
	}

	s.advertiseAddress = cfg.ApiServer.AdvertiseAddresses[0]

	namedCerts := []configv1.NamedCertificate{
		{
			CertInfo: configv1.CertInfo{
				CertFile: cryptomaterial.ServingCertPath(cryptomaterial.KubeAPIServerExternalServingCertDir(certsDir)),
				KeyFile:  cryptomaterial.ServingKeyPath(cryptomaterial.KubeAPIServerExternalServingCertDir(certsDir)),
			},
		},
		{
			CertInfo: configv1.CertInfo{
				CertFile: cryptomaterial.ServingCertPath(cryptomaterial.KubeAPIServerLocalhostServingCertDir(certsDir)),
				KeyFile:  cryptomaterial.ServingKeyPath(cryptomaterial.KubeAPIServerLocalhostServingCertDir(certsDir)),
			},
		},
		{
			CertInfo: configv1.CertInfo{
				CertFile: servingCert,
				KeyFile:  servingKey,
			},
		},
	}
	if len(cfg.ApiServer.NamedCertificates) > 0 {
		for _, namedCertsCfg := range cfg.ApiServer.NamedCertificates {
			//Validate the cert is non-destructive
			certAllowed, err := util.IsCertAllowed(cfg.ApiServer.AdvertiseAddresses[0], cfg.Network.ClusterNetwork, cfg.Network.ServiceNetwork, namedCertsCfg.CertPath, namedCertsCfg.Names)
			if err != nil {
				klog.Warningf("Failed to read NamedCertificate from %s - ignoring: %v", namedCertsCfg.CertPath, err)
				continue
			}

			if !certAllowed {
				klog.Warningf("Certificate %v is not allowed - ignoring", namedCertsCfg)
				continue
			}

			cert := []configv1.NamedCertificate{
				{
					Names: namedCertsCfg.Names,
					CertInfo: configv1.CertInfo{
						CertFile: namedCertsCfg.CertPath,
						KeyFile:  namedCertsCfg.KeyPath,
					},
				},
			}
			// prepend the named certs to the beginning of the slice (so it will take precedence for same SNI)
			namedCerts = append(cert, namedCerts...)
		}
	}

	etcdServers, err := discoverEtcdServers(ctx, s.configuration.BootstrapKubeConfigPath())
	if err != nil {
		return fmt.Errorf("failed to discover etcd servers: %w", err)
	}

	featureGateArgs, err := cfg.ApiServer.FeatureGates.ToApiserverArgs()
	if err != nil {
		return fmt.Errorf("failed to convert feature gates to CLI flags: %w", err)
	}
	// Inject required feature gates into the feature-gates argument.
	enabledRequiredFGs := make(sets.Set[string], 0)
	for _, fg := range config.RequiredFeatureGates {
		enabledRequiredFGs.Insert(fg + "=true")
	}
	featureGateArgs = sets.New(featureGateArgs...).Union(enabledRequiredFGs).UnsortedList()

	overrides := &kubecontrolplanev1.KubeAPIServerConfig{
		APIServerArguments: map[string]kubecontrolplanev1.Arguments{
			"advertise-address":             {s.advertiseAddress},
			"audit-policy-file":             {filepath.Join(config.DataDir, "/resources/kube-apiserver-audit-policies/default.yaml")},
			"audit-log-maxage":              {strconv.Itoa(cfg.ApiServer.AuditLog.MaxFileAge)},
			"audit-log-maxbackup":           {strconv.Itoa(cfg.ApiServer.AuditLog.MaxFiles)},
			"audit-log-maxsize":             {strconv.Itoa(cfg.ApiServer.AuditLog.MaxFileSize)},
			"client-ca-file":                {clientCABundlePath},
			"etcd-cafile":                   {cryptomaterial.CACertPath(cryptomaterial.EtcdSignerDir(certsDir))},
			"etcd-certfile":                 {cryptomaterial.ClientCertPath(etcdClientCertDir)},
			"etcd-keyfile":                  {cryptomaterial.ClientKeyPath(etcdClientCertDir)},
			"etcd-servers":                  etcdServers,
			"kubelet-certificate-authority": {cryptomaterial.CABundlePath(kubeCSRSignerDir)},
			"kubelet-client-certificate":    {cryptomaterial.ClientCertPath(kubeletClientDir)},
			"kubelet-client-key":            {cryptomaterial.ClientKeyPath(kubeletClientDir)},
			// MicroShift nodes expose these two types of addresses. In order to support having more than one
			// node with the current approach (which is running a stand alone kubelet and share certificates
			// with the master node) we need to use names only because of the way certificates are generated.
			// The names are fed through the subjectAltNames configuration parameter, and using master node
			// IP in the certificates when having more than one node is not possible due to apiserver SNI
			// limitations. For this, we prefer using names and IPs as a fallback, supporting both single
			// and multi node.
			"kubelet-preferred-address-types": {"Hostname", "InternalIP"},
			"service-cluster-ip-range":        {strings.Join(cfg.Network.ServiceNetwork, ",")},

			"proxy-client-cert-file":           {cryptomaterial.ClientCertPath(aggregatorClientCertDir)},
			"proxy-client-key-file":            {cryptomaterial.ClientKeyPath(aggregatorClientCertDir)},
			"requestheader-client-ca-file":     {aggregatorCAPath},
			"service-account-signing-key-file": {filepath.Join(config.DataDir, "/resources/kube-apiserver/secrets/service-account-key/service-account.key")},
			"service-node-port-range":          {cfg.Network.ServiceNodePortRange},
			"tls-cert-file":                    {servingCert},
			"tls-private-key-file":             {servingKey},
			"disable-admission-plugins": {
				"authorization.openshift.io/RestrictSubjectBindings",
				"authorization.openshift.io/ValidateRoleBindingRestriction",
				"autoscaling.openshift.io/ManagementCPUsOverride",
				"config.openshift.io/DenyDeleteClusterConfiguration",
				"config.openshift.io/ValidateAPIServer",
				"config.openshift.io/ValidateAuthentication",
				"config.openshift.io/ValidateConsole",
				"config.openshift.io/ValidateFeatureGate",
				"config.openshift.io/ValidateImage",
				"config.openshift.io/ValidateOAuth",
				"config.openshift.io/ValidateProject",
				"config.openshift.io/ValidateScheduler",
				"image.openshift.io/ImagePolicy",
				"quota.openshift.io/ClusterResourceQuota",
				"quota.openshift.io/ValidateClusterResourceQuota",
			},
			"enable-admission-plugins":                {},
			"send-retry-after-while-not-ready-once":   {"true"},
			"shutdown-delay-duration":                 {"0s"},
			"shutdown-watch-termination-grace-period": {"250ms"},
			"feature-gates":                           featureGateArgs,
		},
		GenericAPIServerConfig: configv1.GenericAPIServerConfig{
			AdmissionConfig: configv1.AdmissionConfig{
				PluginConfig: map[string]configv1.AdmissionPluginConfig{
					"route.openshift.io/RouteHostAssignment": {
						Configuration: runtime.RawExtension{
							Object: &hostassignmentv1.HostAssignmentAdmissionConfig{
								TypeMeta: metav1.TypeMeta{
									APIVersion: "route.openshift.io/v1",
									Kind:       "HostAssignmentAdmissionConfig",
								},
								Domain: "apps." + cfg.DNS.BaseDomain,
							},
						},
					},
				},
			},
			// from cluster-kube-apiserver-operator
			CORSAllowedOrigins: []string{
				`//127\.0\.0\.1(:|$)`,
				`//localhost(:|$)`,
			},
			ServingInfo: configv1.HTTPServingInfo{
				ServingInfo: configv1.ServingInfo{
					BindAddress:       net.JoinHostPort("0.0.0.0", strconv.Itoa(cfg.ApiServer.Port)),
					MinTLSVersion:     cfg.ApiServer.TLS.MinVersion,
					CipherSuites:      cfg.ApiServer.TLS.CipherSuites,
					NamedCertificates: namedCerts,
				},
			},
		},
		ServiceAccountPublicKeyFiles: []string{
			filepath.Join(config.DataDir, "/resources/kube-apiserver/secrets/service-account-key/service-account.pub"),
		},
		ServicesNodePortRange: cfg.Network.ServiceNodePortRange,
	}

	overridesBytes, err := json.Marshal(overrides)
	if err != nil {
		return err
	}

	s.kasConfigBytes, err = resourcemerge.MergePrunedProcessConfig(
		&kubecontrolplanev1.KubeAPIServerConfig{},
		map[string]resourcemerge.MergeFunc{
			".apiServerArguments.enable-admission-plugins": func(dst interface{}, src interface{}, currentPath string) (interface{}, error) {
				var result []interface{}

				for _, existing := range dst.([]interface{}) {
					drop := false
					for _, disabled := range overrides.APIServerArguments["disable-admission-plugins"] {
						if existing == disabled {
							drop = true
						}
					}
					if !drop {
						result = append(result, existing)
					}
				}

				result = append(result, src.([]interface{})...)

				return result, nil
			},
		},
		append(baseKubeAPIServerConfigs, overridesBytes)...,
	)
	if err != nil {
		return err
	}

	return nil
}

func (s *KubeAPIServer) configureAuditPolicy(cfg *config.Config) error {
	p, err := apiserver.GetPolicy(cfg.ApiServer.AuditLog.Profile)
	if err != nil {
		return err
	}
	path := filepath.Join(config.DataDir, "resources", "kube-apiserver-audit-policies", "default.yaml")
	if err := os.MkdirAll(filepath.Dir(path), os.FileMode(0700)); err != nil {
		return err
	}
	data, err := yaml.Marshal(p)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0400)
}

func (s *KubeAPIServer) Run(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
	defer close(stopped)
	if err := s.configure(ctx, s.configuration); err != nil {
		return fmt.Errorf("configuration failed: %w", err)
	}

	restConfig, err := clientcmd.BuildConfigFromFlags("", s.configuration.KubeConfigPath(config.KubeAdmin))
	if err != nil {
		return err
	}
	coreClient, err := coreclient.NewForConfig(restConfig)
	if err != nil {
		return err
	}

	fd, err := os.CreateTemp("", "kube-apiserver-config-*.yaml")
	if err != nil {
		return err
	}
	defer func() {
		err := os.Remove(fd.Name())
		if err != nil {
			klog.Warningf("failed to delete temporary kube-apiserver config file: %v", err)
		}
	}()

	err = func() error {
		defer func() { _ = fd.Close() }()
		_, err = io.Copy(fd, bytes.NewBuffer(s.kasConfigBytes))
		return err
	}()
	if err != nil {
		return err
	}

	// audit logs go here
	if err := os.MkdirAll("/var/log/kube-apiserver", 0700); err != nil {
		return err
	}

	// The rebase patch keeps OS signal handling out of the embedded command.
	// ExecuteContext below gives ServiceManager control of when it drains.
	cmd := kubeapiserver.NewAPIServerCommand()
	cmd.SetArgs([]string{
		"--openshift-config", fd.Name(),
		"-v", strconv.Itoa(s.verbosity),
	})

	return util.RunWithReadiness(ctx, s.Name(), ready, cmd.ExecuteContext, func(ctx context.Context) error {
		startupCtx, cancel := context.WithTimeout(ctx, kubeAPIStartupTimeout)
		defer cancel()
		err := wait.PollUntilContextCancel(startupCtx, 200*time.Millisecond, true, func(ctx context.Context) (bool, error) {
			var status int
			if err := coreClient.RESTClient().Get().AbsPath("/readyz").Do(ctx).StatusCode(&status).Error(); err != nil {
				klog.Infof("%q not yet ready: %v", s.Name(), err)
				return false, nil
			}
			if status < 200 || status >= 400 {
				klog.Infof("%q not yet ready: received http status %d", s.Name(), status)
				return false, nil
			}
			return true, ctx.Err()
		})
		if err != nil {
			return fmt.Errorf("readiness check failed: %w", err)
		}
		return waitForSystemNamespaces(startupCtx, coreClient.Namespaces())
	})
}

func waitForSystemNamespaces(ctx context.Context, namespaces coreclient.NamespaceInterface) error {
	// The API server's system-namespaces controller creates them asynchronously
	// after its post-start hook. /readyz alone does not guarantee their existence.
	for _, name := range [...]string{metav1.NamespaceSystem, metav1.NamespacePublic} {
		err := wait.PollUntilContextCancel(ctx, 100*time.Millisecond, true, func(ctx context.Context) (bool, error) {
			_, err := namespaces.Get(ctx, name, metav1.GetOptions{})
			if apierrors.IsNotFound(err) {
				return false, nil
			}
			return err == nil, err
		})
		if err != nil {
			return fmt.Errorf("waiting for namespace %q: %w", name, err)
		}
	}
	return nil
}

func discoverEtcdServers(ctx context.Context, kubeconfigPath string) ([]string, error) {
	certsDir := cryptomaterial.CertsDirectory(config.DataDir)
	etcdPeerCertDir := cryptomaterial.EtcdPeerCertDir(certsDir)

	tlsInfo := transport.TLSInfo{
		CertFile:      cryptomaterial.PeerCertPath(etcdPeerCertDir),
		KeyFile:       cryptomaterial.PeerKeyPath(etcdPeerCertDir),
		TrustedCAFile: cryptomaterial.CACertPath(cryptomaterial.EtcdSignerDir(certsDir)),
	}
	tlsConfig, err := tlsInfo.ClientConfig()
	if err != nil {
		return nil, fmt.Errorf("failed to create etcd client TLS config: %v", err)
	}

	client, err := clientv3.New(clientv3.Config{
		DialTimeout: 5 * time.Second,
		Endpoints:   []string{"https://localhost:2379"},
		TLS:         tlsConfig,
		Context:     ctx,
	})
	if err != nil {
		return nil, fmt.Errorf("failed to create etcd client: %w", err)
	}
	defer func() { _ = client.Close() }()

	st, err := client.Status(ctx, "localhost:2379")
	if err != nil {
		return nil, fmt.Errorf("failed to get etcd status: %w", err)
	}

	// If I am not a learner it means I am a voting member, so connecting to my own etcd instance
	// is fine because everything is synced.
	if !st.IsLearner {
		return []string{"https://localhost:2379"}, nil
	}

	// If I am a learner I need to connect to a member, retrieve the list of voting
	// members and connect to all of them.
	kubeconfig, err := clientcmd.LoadFromFile(kubeconfigPath)
	if err != nil {
		return nil, fmt.Errorf("failed to load bootstrap kubeconfig: %w", err)
	}

	if kubeconfig == nil || kubeconfig.Clusters == nil || len(kubeconfig.Clusters) == 0 {
		return nil, fmt.Errorf("invalid bootstrap kubeconfig: no clusters found")
	}

	if len(kubeconfig.Clusters) > 1 {
		return nil, fmt.Errorf("invalid bootstrap kubeconfig: multiple clusters found")
	}

	var etcdHost string
	for _, cluster := range kubeconfig.Clusters {
		etcdHost = cluster.Server
		break
	}

	if etcdHost == "" {
		return nil, fmt.Errorf("failed to extract etcd hostname from bootstrap kubeconfig")
	}

	etcdHost = strings.TrimPrefix(etcdHost, "https://")
	etcdHost, _, _ = net.SplitHostPort(etcdHost)
	etcdHost = fmt.Sprintf("https://%s", net.JoinHostPort(etcdHost, "2379"))
	client, err = clientv3.New(clientv3.Config{
		DialTimeout: 5 * time.Second,
		Endpoints:   []string{etcdHost},
		TLS:         tlsConfig,
		Context:     ctx,
	})
	if err != nil {
		return nil, fmt.Errorf("failed to create etcd client: %w", err)
	}

	resp, err := client.MemberList(ctx)
	if err != nil {
		return nil, fmt.Errorf("failed to retrieve etcd member list: %w", err)
	}

	var members []string
	for _, member := range resp.Members {
		if !member.IsLearner {
			members = append(members, member.ClientURLs...)
		}
	}
	return members, nil
}
