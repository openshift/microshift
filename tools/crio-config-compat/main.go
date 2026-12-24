// crio-config-compat adapts CentOS Stream 10 vendor defaults for older CRI-O builds.
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Package pair from the COS10 amd64 and arm64 runs that reproduced the
// incompatibility. On a bump, retest without the workaround before updating it.
const expectedPackageVersions = `cri-o 0:5.2.0-202612152328.p2.gd72bfa6.assembly.stream.el9
containers-common 6:6.0-3.el10`

func main() {
	root := flag.String("root", "/", "root of the installed filesystem to configure")
	flag.Parse()

	if err := run(filepath.Clean(*root), queryPackageVersions); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "ERROR: %v\n", err) // Best effort; the command still exits nonzero.
		os.Exit(1)
	}
}

// run applies the whole compatibility configuration below root.
func run(root string, queryVersions func(string) (string, error)) error {
	versions, err := queryVersions(root)
	if err != nil {
		return err
	}
	if actual := strings.TrimSpace(versions); actual != expectedPackageVersions {
		return fmt.Errorf("unreviewed CRI-O package combination in %s; revalidate without the workaround first\nexpected:\n%s\ninstalled:\n%s",
			root, expectedPackageVersions, actual)
	}
	for _, name := range []string{"policy.json", "storage.conf"} {
		path := filepath.Join(root, vendorConfigDir, name)
		if info, err := os.Stat(path); err != nil {
			return fmt.Errorf("checking vendor configuration in target root: %w", err)
		} else if !info.Mode().IsRegular() {
			return fmt.Errorf("expected a regular vendor configuration file: %s", path)
		}
	}
	if err := configureSignatureConfig(root); err != nil {
		return err
	}
	return configureStorage(root)
}

func queryPackageVersions(root string) (string, error) {
	cmd := exec.Command("rpm", "--root", root, "-q", "--qf",
		`%{NAME} %{EPOCHNUM}:%{VERSION}-%{RELEASE}\n`, "cri-o", "containers-common")
	out, err := cmd.Output()
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return "", fmt.Errorf("querying CRI-O packages in %s: %w: %s", root, err,
				strings.TrimSpace(string(out)+"\n"+string(exitErr.Stderr)))
		}
		return "", fmt.Errorf("querying CRI-O packages in %s: %w", root, err)
	}
	return string(out), nil
}

func infof(format string, args ...any) {
	_, _ = fmt.Fprintf(os.Stderr, "INFO: "+format+"\n", args...) // Progress logging is best effort.
}

func pathExists(path string) (bool, error) {
	_, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return false, nil
	}
	return err == nil, err
}

// publishFile writes atomically without replacing an existing destination.
func publishFile(path string, data []byte) (err error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer func() {
		if cleanupErr := os.Remove(tmp.Name()); cleanupErr != nil && !os.IsNotExist(cleanupErr) {
			if err == nil {
				// The link succeeded; undo publication before reporting failure.
				cleanupErr = errors.Join(cleanupErr, os.Remove(path))
			}
			err = errors.Join(err, cleanupErr)
		}
	}()
	if err := tmp.Chmod(0o644); err != nil {
		return errors.Join(err, tmp.Close())
	}
	_, writeErr := tmp.Write(data)
	if err := errors.Join(writeErr, tmp.Close()); err != nil {
		return err
	}
	return os.Link(tmp.Name(), path)
}
