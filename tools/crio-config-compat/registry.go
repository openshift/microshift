package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"gopkg.in/yaml.v3"
)

const (
	// Vendor configuration shipped by containers-common 6.0.
	vendorConfigDir = "usr/share/containers"
	// Local configuration read by the CRI-O container libraries.
	localConfigDir = "etc/containers"
)

// configureSignatureConfig makes the packaged signature policy and
// registry-discovery configuration available under /etc/containers for
// CRI-O builds that do not read the vendor location. Existing files are
// preserved, and vendor files that would redefine an already configured
// registry namespace are skipped because a duplicate namespace is a fatal
// configuration error for the container libraries.
func configureSignatureConfig(root string) error {
	if err := copyIfMissing(
		filepath.Join(root, vendorConfigDir, "policy.json"),
		filepath.Join(root, localConfigDir, "policy.json"),
	); err != nil {
		return err
	}

	vendorDir := filepath.Join(root, vendorConfigDir, "registries.d")
	localDir := filepath.Join(root, localConfigDir, "registries.d")

	vendorFiles, err := yamlFiles(vendorDir)
	if err != nil {
		return err
	}
	if len(vendorFiles) == 0 {
		infof("No vendor registry discovery configuration in %s", vendorDir)
		return nil
	}

	// Collect the namespaces that are already configured locally so that
	// vendor files conflicting with them can be skipped as a whole.
	localFiles, err := yamlFiles(localDir)
	if err != nil {
		return err
	}
	configured := map[string]bool{}
	for _, path := range localFiles {
		names, err := registryNamespaces(path)
		if err != nil {
			return err
		}
		for name := range names {
			configured[name] = true
		}
	}

	for _, src := range vendorFiles {
		dst := filepath.Join(localDir, filepath.Base(src))
		exists, err := pathExists(dst)
		if err != nil {
			return err
		}
		if exists {
			infof("Preserving existing %s", dst)
			continue
		}
		names, err := registryNamespaces(src)
		if err != nil {
			return err
		}
		conflict := false
		for name := range names {
			conflict = conflict || configured[name]
		}
		if conflict {
			infof("Skipping %s: registry namespace already configured under %s", src, localDir)
			continue
		}
		if err := copyFile(src, dst); err != nil {
			return err
		}
		for name := range names {
			configured[name] = true
		}
		infof("Installed %s", dst)
	}
	return nil
}

// copyIfMissing copies required vendor configuration unless a local version exists.
func copyIfMissing(src, dst string) error {
	exists, err := pathExists(dst)
	if err != nil {
		return err
	}
	if exists {
		infof("Preserving existing %s", dst)
		return nil
	}
	if err := copyFile(src, dst); err != nil {
		return err
	}
	infof("Installed %s", dst)
	return nil
}

func copyFile(src, dst string) error {
	data, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	return publishFile(dst, data)
}

func yamlFiles(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var paths []string
	for _, entry := range entries {
		if !entry.IsDir() && strings.HasSuffix(entry.Name(), ".yaml") {
			paths = append(paths, filepath.Join(dir, entry.Name()))
		}
	}
	return paths, nil
}

// registryNamespaces returns the signature namespaces defined by a
// registries.d file: the default-docker entry and every key of the docker
// mapping.
func registryNamespaces(path string) (map[string]bool, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var config struct {
		DefaultDocker map[string]any `yaml:"default-docker"`
		Docker        map[string]any `yaml:"docker"`
	}
	if err := yaml.Unmarshal(data, &config); err != nil {
		return nil, fmt.Errorf("parsing %s: %w", path, err)
	}
	names := map[string]bool{}
	if config.DefaultDocker != nil {
		names["default-docker"] = true
	}
	for name := range config.Docker {
		names[name] = true
	}
	return names, nil
}
