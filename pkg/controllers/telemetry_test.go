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

func TestParseTelemetryPullSecret(t *testing.T) {
	for _, tc := range []struct {
		name    string
		data    string
		want    string
		wantErr string
	}{
		{
			name: "cloud credentials",
			data: `{"auths":{"cloud.openshift.com":{"auth":"telemetry-token"},"registry.example.com":{"auth":"registry-token"}}}`,
			want: "telemetry-token",
		},
		{
			name:    "wrong pull secret",
			data:    `{"auths":{"registry.example.com":{"auth":"registry-token"}}}`,
			wantErr: "cloud.openshift.com not found",
		},
		{
			name:    "missing auths",
			data:    `{}`,
			wantErr: "auths not found",
		},
		{
			name:    "missing cloud auth",
			data:    `{"auths":{"cloud.openshift.com":{}}}`,
			wantErr: "auth not found",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parsePullSecret([]byte(tc.data))
			if tc.wantErr != "" {
				if err == nil || err.Error() != tc.wantErr {
					t.Fatalf("parsePullSecret() error = %v, want %q", err, tc.wantErr)
				}
			} else if err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Errorf("parsePullSecret() = %q, want %q", got, tc.want)
			}
		})
	}
}
