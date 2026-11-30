package controllers

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/openshift/microshift/pkg/config"
)

func TestTelemetryManagerDisabledFromConfig(t *testing.T) {
	dir := t.TempDir()
	configFile := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(configFile, []byte("telemetry:\n  status: Disabled\n  endpoint: http://telemetry.invalid/api/v1/write\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg, err := config.LoadConfig(configFile, filepath.Join(dir, "config.d"))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	ready, stopped := make(chan struct{}), make(chan struct{})
	// Disabled telemetry must return successfully and close both lifecycle channels.
	if err := NewTelemetryManager(cfg).Run(ctx, ready, stopped); err != nil {
		t.Fatalf("disabled telemetry must stop successfully: %v", err)
	}
	for name, channel := range map[string]<-chan struct{}{"ready": ready, "stopped": stopped} {
		select {
		case <-channel:
		default:
			t.Errorf("disabled telemetry did not close %s", name)
		}
	}
}
