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
