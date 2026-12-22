package controllers

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/openshift/microshift/pkg/config"
	"github.com/stretchr/testify/require"
)

func TestKubeAPIServerAuditLogArguments(t *testing.T) {
	for _, tc := range []struct {
		name    string
		dropin  string
		wantAge string
		wantNum string
		wantMB  string
	}{
		{
			name:    "custom rotation",
			dropin:  "apiServer:\n  auditLog:\n    maxFileAge: 7\n    maxFiles: 3\n    maxFileSize: 42\n",
			wantAge: "7", wantNum: "3", wantMB: "42",
		},
		{
			name:    "default rotation",
			dropin:  "{}\n",
			wantAge: "0", wantNum: "10", wantMB: "200",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dropInDir := t.TempDir()
			require.NoError(t, os.WriteFile(filepath.Join(dropInDir, "10-audit.yaml"), []byte(tc.dropin), 0600))
			cfg, err := config.LoadConfig(filepath.Join(t.TempDir(), "config.yaml"), dropInDir)
			require.NoError(t, err)

			maxAge, maxBackup, maxSize := auditLogArgumentValues(cfg.ApiServer.AuditLog)
			require.Equal(t, tc.wantAge, maxAge)
			require.Equal(t, tc.wantNum, maxBackup)
			require.Equal(t, tc.wantMB, maxSize)
		})
	}
}
