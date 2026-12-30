package main

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/BurntSushi/toml"
)

func writeFixture(t *testing.T, root, name, content string) {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func fileExists(t *testing.T, path string) bool {
	t.Helper()
	exists, err := pathExists(path)
	if err != nil {
		t.Fatal(err)
	}
	return exists
}

func storageFixture(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	writeFixture(t, root, vendorConfigDir+"/storage.conf", "[storage]\ndriver = 'overlay'\n")
	writeFixture(t, root, vendorConfigDir+"/storage.conf.d/10-stores.conf", `
[storage.options]
additionalimagestores = ["/vendor", {append = true}]
`)
	writeFixture(t, root, vendorConfigDir+"/storage.rootful.conf.d/20-overlay.conf", `
[storage.options.overlay]
mountopt = "nodev,metacopy=on"
`)
	return root
}

func TestStorageMerge(t *testing.T) {
	root := storageFixture(t)
	writeFixture(t, root, localConfigDir+"/storage.conf.d/30-local.conf", `
[storage.options]
additionalimagestores = ["/local"]
`)
	writeFixture(t, root, vendorConfigDir+"/storage.rootless.conf.d/40-ignore.conf", `
[storage.options.overlay]
mountopt = "nodev"
`)
	if err := configureStorage(root); err != nil {
		t.Fatal(err)
	}

	// Decode the array as plain strings, just as the older reader does.
	var output struct {
		Storage struct {
			Driver  string
			Options struct {
				Stores  []string `toml:"additionalimagestores"`
				Overlay struct{ MountOpt string }
			}
		}
	}
	if _, err := toml.DecodeFile(filepath.Join(root, crioStorageConf), &output); err != nil {
		t.Fatal(err)
	}
	storage := output.Storage
	if storage.Driver != "overlay" || storage.Options.Overlay.MountOpt != "nodev,metacopy=on" ||
		!slices.Equal(storage.Options.Stores, []string{"/vendor", "/local"}) {
		t.Fatalf("unexpected merged storage settings: %+v", storage)
	}
}

func TestStorageDropInRetry(t *testing.T) {
	root := storageFixture(t)
	blocker := filepath.Dir(filepath.Join(root, crioStorageUnit))
	if err := os.MkdirAll(filepath.Dir(blocker), 0o755); err != nil {
		t.Fatal(err)
	}
	// The unit path is absent, but creating its parent fails.
	if err := os.Symlink(filepath.Join(root, "missing"), blocker); err != nil {
		t.Fatal(err)
	}
	if err := configureStorage(root); err == nil {
		t.Fatal("expected drop-in installation to fail")
	}
	if fileExists(t, filepath.Join(root, crioStorageConf)) {
		t.Fatal("storage config left behind after drop-in failure")
	}
	if err := os.Remove(blocker); err != nil {
		t.Fatal(err)
	}
	if err := configureStorage(root); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(root, crioStorageUnit))
	if err != nil || string(data) != crioStorageEnv {
		t.Fatalf("retry did not install the expected drop-in: %q, %v", data, err)
	}
}

func TestLocalOnlyStorageDropIns(t *testing.T) {
	for _, dir := range []string{"storage.conf.d", "storage.rootful.conf.d"} {
		t.Run(dir, func(t *testing.T) {
			root := t.TempDir()
			writeFixture(t, root, vendorConfigDir+"/storage.conf", "[storage]\ndriver = 'overlay'\n")
			if err := configureStorage(root); err != nil {
				t.Fatal(err)
			}
			path := filepath.Join(root, crioStorageConf)
			if fileExists(t, path) {
				t.Fatal("generated storage config without any drop-ins")
			}
			writeFixture(t, root, filepath.Join(localConfigDir, dir, "10-local.conf"), "[storage]\ndriver = 'vfs'\n")
			if err := configureStorage(root); err != nil {
				t.Fatal(err)
			}
			var output struct{ Storage struct{ Driver string } }
			if _, err := toml.DecodeFile(path, &output); err != nil {
				t.Fatal(err)
			}
			if output.Storage.Driver != "vfs" {
				t.Fatalf("local drop-in was not applied: driver = %q", output.Storage.Driver)
			}
		})
	}
}

func TestInvalidStorageDropInPath(t *testing.T) {
	root := storageFixture(t)
	writeFixture(t, root, localConfigDir+"/storage.conf.d", "")
	if err := configureStorage(root); err == nil {
		t.Fatal("expected inspection of the invalid drop-in directory to fail")
	}
}

func TestUnknownStorageKey(t *testing.T) {
	root := storageFixture(t)
	const dropIn = "etc/containers/storage.conf.d/99-unknown.conf"
	writeFixture(t, root, dropIn, "[storage.options.overlay]\nunknown_option = true\n")
	err := configureStorage(root)
	if err == nil || !strings.Contains(err.Error(), filepath.Join(root, dropIn)) ||
		!strings.Contains(err.Error(), "storage.options.overlay.unknown_option") {
		t.Fatalf("expected an error identifying the source file and unknown key, got %v", err)
	}
	if fileExists(t, filepath.Join(root, crioStorageConf)) || fileExists(t, filepath.Join(root, crioStorageUnit)) {
		t.Fatal("storage configuration was published despite the unknown key")
	}
}

func TestPreserveExplicitStorageKeys(t *testing.T) {
	root := storageFixture(t)
	writeFixture(t, root, vendorConfigDir+"/storage.conf", `
[storage]
driver = "overlay"
transient_store = true
imagestore = "/vendor"

[storage.options]
auto-userns-min-size = 1024

[storage.options.pull_options]
"option.with.dots" = ""
`)
	writeFixture(t, root, localConfigDir+"/storage.conf.d/99-empty.conf", `
[storage]
transient_store = false
imagestore = ""
driver_priority = []

[storage.options]
auto-userns-min-size = 0

[storage.options.vfs]
`)
	if err := configureStorage(root); err != nil {
		t.Fatal(err)
	}
	var output map[string]any
	metadata, err := toml.DecodeFile(filepath.Join(root, crioStorageConf), &output)
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range [][]string{
		{"storage", "transient_store"},
		{"storage", "imagestore"},
		{"storage", "driver_priority"},
		{"storage", "options", "auto-userns-min-size"},
		{"storage", "options", "pull_options", "option.with.dots"},
		{"storage", "options", "vfs"},
	} {
		if !metadata.IsDefined(key...) {
			t.Errorf("missing explicit setting %v", key)
		}
	}
	storage := output["storage"].(map[string]any)
	options := storage["options"].(map[string]any)
	if storage["transient_store"] != false || storage["imagestore"] != "" ||
		options["auto-userns-min-size"] != int64(0) {
		t.Errorf("explicit zero-valued overrides not retained: %v", storage)
	}
	if metadata.IsDefined("storage", "runroot") {
		t.Error("an unspecified setting was added")
	}
}

func TestPreserveZeroValuedStorageTable(t *testing.T) {
	root := t.TempDir()
	writeFixture(t, root, vendorConfigDir+"/storage.conf", "[storage]\ndriver = 'overlay'\n[storage.options.overlay]\nmountopt = 'nodev'\n")
	writeFixture(t, root, localConfigDir+"/storage.conf.d/99-empty.conf", "[storage.options.overlay]\nmountopt = ''\n")
	if err := configureStorage(root); err != nil {
		t.Fatal(err)
	}
	var output struct {
		Storage struct {
			Options struct {
				Overlay struct{ MountOpt string }
			}
		}
	}
	metadata, err := toml.DecodeFile(filepath.Join(root, crioStorageConf), &output)
	if err != nil {
		t.Fatal(err)
	}
	if !metadata.IsDefined("storage", "options", "overlay", "mountopt") || output.Storage.Options.Overlay.MountOpt != "" {
		t.Fatal("expected an explicit empty overlay mountopt")
	}
	if metadata.IsDefined("storage", "options", "vfs") {
		t.Fatal("an unspecified storage table was added")
	}
}

func TestSignatureOverrides(t *testing.T) {
	root := storageFixture(t)
	writeFixture(t, root, vendorConfigDir+"/policy.json", `{"default":[{"type":"reject"}]}`)
	const localPolicy = `{"default":[{"type":"insecureAcceptAnything"}]}`
	writeFixture(t, root, localConfigDir+"/policy.json", localPolicy)
	writeFixture(t, root, localConfigDir+"/registries.d/local.yaml", "docker:\n  registry.access.redhat.com: {}\n")
	writeFixture(t, root, vendorConfigDir+"/registries.d/ubi.yaml", "docker:\n  registry.access.redhat.com: {}\n")
	writeFixture(t, root, vendorConfigDir+"/registries.d/redhat.yaml", "docker:\n  registry.redhat.io: {}\n")
	if err := run(root, expectedVersions); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(root, localConfigDir, "policy.json"))
	if err != nil || string(data) != localPolicy {
		t.Fatalf("local policy was not preserved: %q, %v", data, err)
	}
	if dir := filepath.Join(root, localConfigDir, "registries.d"); fileExists(t, filepath.Join(dir, "ubi.yaml")) ||
		!fileExists(t, filepath.Join(dir, "redhat.yaml")) {
		t.Fatal("expected only the non-conflicting vendor registry file to be installed")
	}
}

func TestMissingVendorConfiguration(t *testing.T) {
	if err := run(t.TempDir(), expectedVersions); err == nil {
		t.Fatal("expected an empty target root to be rejected")
	}
}

func expectedVersions(string) (string, error) {
	return expectedPackageVersions + "\n", nil
}

func TestRejectUnreviewedPackageVersions(t *testing.T) {
	queryFailure := errors.New("RPM database unavailable")
	for _, test := range []struct {
		name     string
		versions string
		queryErr error
		want     string
	}{
		{"CRI-O release bump", strings.Replace(expectedPackageVersions, ".p2.", ".p3.", 1), nil, ".p3."},
		{"containers-common version bump", strings.Replace(expectedPackageVersions, "6.0-3", "6.1-1", 1), nil, "6.1-1"},
		{"query failed", "", queryFailure, queryFailure.Error()},
	} {
		t.Run(test.name, func(t *testing.T) {
			root := storageFixture(t)
			writeFixture(t, root, vendorConfigDir+"/policy.json", `{"default":[{"type":"reject"}]}`)
			err := run(root, func(target string) (string, error) {
				if target != root {
					t.Fatalf("queried %q instead of target root %q", target, root)
				}
				return test.versions, test.queryErr
			})
			if err == nil || !strings.Contains(err.Error(), test.want) {
				t.Fatalf("expected an error containing %q, got %v", test.want, err)
			}
			if fileExists(t, filepath.Join(root, localConfigDir, "policy.json")) ||
				fileExists(t, filepath.Join(root, crioStorageConf)) ||
				fileExists(t, filepath.Join(root, crioStorageUnit)) {
				t.Fatal("configuration was written despite the failed version check")
			}
		})
	}
}
