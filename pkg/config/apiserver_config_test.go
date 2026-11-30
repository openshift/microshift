package config

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestUnknownAuditProfileIsRejected(t *testing.T) {
	cfg, err := getActiveConfigFromYAMLDropins([][]byte{[]byte(`
apiServer:
  auditLog:
    profile: Unknown
`)})
	require.ErrorContains(t, err, "invalid value for apiserver.auditlog.profile")
	require.Nil(t, cfg)
}

func TestUnsupportedTLSCipherSuiteIsRejected(t *testing.T) {
	cfg, err := getActiveConfigFromYAMLDropins([][]byte{[]byte(`
apiServer:
  tls:
    cipherSuites:
      - TLS_INVALID_CIPHER
    minVersion: VersionTLS12
`)})
	require.ErrorContains(t, err, "unsupported cipher suite TLS_INVALID_CIPHER")
	require.Nil(t, cfg)
}
