package config

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestLoadForEtcdMergesOnlyRelevantSettings(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "config.yaml")
	dropIns := filepath.Join(dir, "config.d")
	require.NoError(t, os.Mkdir(dropIns, 0700))
	require.NoError(t, os.WriteFile(main, []byte(`
node:
  hostnameOverride: edge-node
  nodeIP: 192.0.2.10
  nodeIPv6: false
apiServer:
  subjectAltNames: {not: a-list}
  tls:
    minVersion: VersionTLS12
    cipherSuites: [TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256]
network: invalid
etcd:
  memoryLimitMB: invalid
`), 0600))
	require.NoError(t, os.WriteFile(filepath.Join(dropIns, "20-etcd.yaml"), []byte(`
node:
  nodeIP: 2001:db8::20
apiServer:
  tls:
    cipherSuites: [TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256]
`), 0600))
	require.NoError(t, os.WriteFile(filepath.Join(dropIns, "10-etcd.yaml"), []byte(`
node:
  nodeIP: 192.0.2.11
`), 0600))

	files, err := readConfigFiles(main, dropIns)
	require.NoError(t, err)
	got, err := loadForEtcd(files)
	require.NoError(t, err)
	require.Equal(t, "edge-node", got.NodeName)
	require.Equal(t, "2001:db8::20", got.NodeIP)
	require.Equal(t, TLSConfig{
		MinVersion:   "VersionTLS12",
		CipherSuites: []string{"TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256"},
	}, got.TLS)
}

func TestLoadForEtcdDefaults(t *testing.T) {
	files := [][]byte{[]byte("node: {nodeIP: 192.0.2.42}\n")}
	got, err := loadForEtcd(files)
	require.NoError(t, err)
	hostname, err := os.Hostname()
	require.NoError(t, err)
	require.Equal(t, hostname, got.NodeName)
	require.Equal(t, "192.0.2.42", got.NodeIP)
	require.Equal(t, "VersionTLS12", got.TLS.MinVersion)
	require.Contains(t, got.TLS.CipherSuites, "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256")
	require.EqualValues(t, 8*1024*1024*1024, got.QuotaBackendBytes)
	require.EqualValues(t, 100*1024*1024, got.MinDefragBytes)
	require.EqualValues(t, 45, got.MaxFragmentedPercentage)
	require.Equal(t, 5*time.Minute, got.DefragCheckFreq)
}

func TestLoadForEtcdRejectsInvalidRelevantSettings(t *testing.T) {
	for _, tc := range []struct {
		name, yaml, message string
	}{
		{"node IP", "node: {nodeIP: not-an-ip}\n", "node.nodeIP"},
		{"TLS policy", "apiServer: {tls: {minVersion: VersionTLS12, cipherSuites: [unsupported]}}\n", "unsupported cipher suite unsupported"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			files := [][]byte{[]byte("node: {hostnameOverride: edge-node, nodeIP: 192.0.2.42}\n"), []byte(tc.yaml)}
			_, err := loadForEtcd(files)
			require.ErrorContains(t, err, tc.message)
		})
	}
}
