package components

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/openshift/microshift/pkg/config"
)

func loadComponentTestConfig(t *testing.T, dropins ...string) *config.Config {
	t.Helper()
	dir := t.TempDir()
	mainFile := filepath.Join(dir, "config.yaml")
	dropInDir := filepath.Join(dir, "config.d")
	if err := os.WriteFile(mainFile, []byte("{}\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(dropInDir, 0700); err != nil {
		t.Fatal(err)
	}
	for i, contents := range dropins {
		if err := os.WriteFile(filepath.Join(dropInDir, fmt.Sprintf("%03d.yaml", i)), []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	cfg, err := config.LoadConfig(mainFile, dropInDir)
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}
