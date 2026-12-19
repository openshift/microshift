package config

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestConfigFilePrecedence(t *testing.T) {
	dir := t.TempDir()
	mainFile := filepath.Join(dir, "config.yaml")
	dropInDir := filepath.Join(dir, "config.d")
	require.NoError(t, os.Mkdir(dropInDir, 0700))

	// Deliberately create 20 before 10: file names determine precedence.
	for _, file := range []struct {
		path     string
		contents string
	}{
		{mainFile, "dns:\n  resources:\n    requests:\n      cpu: 80m\n      memory: 90Mi\n"},
		{filepath.Join(dropInDir, "20-last.yaml"), "dns:\n  resources:\n    requests:\n      cpu: 120m\n"},
		{filepath.Join(dropInDir, "10-first.yaml"), "dns:\n  resources:\n    requests:\n      cpu: 100m\n"},
	} {
		require.NoError(t, os.WriteFile(file.path, []byte(file.contents), 0600))
	}

	cfg, err := LoadConfig(mainFile, dropInDir)
	require.NoError(t, err)
	require.Equal(t, map[string]string{"cpu": "120m", "memory": "90Mi"}, cfg.DNS.Resources.Requests)
	require.Empty(t, cfg.DNS.Resources.Limits)
}
