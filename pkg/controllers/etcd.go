/*
Copyright © 2021 MicroShift Contributors

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

	http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/
package controllers

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/openshift/microshift/pkg/config"
	"github.com/openshift/microshift/pkg/util/cryptomaterial"
	klog "k8s.io/klog/v2"

	etcdpb "go.etcd.io/etcd/api/v3/etcdserverpb"
	"go.etcd.io/etcd/client/pkg/v3/tlsutil"
	"google.golang.org/grpc"
	"google.golang.org/grpc/backoff"
	"google.golang.org/grpc/credentials"
)

const (
	etcdReadinessEndpoint       = "localhost:2379"
	etcdReadinessTimeout        = time.Minute
	etcdReadinessAttemptTimeout = 10 * time.Second
	etcdReadinessRetryInterval  = 100 * time.Millisecond
)

type EtcdService struct {
	memoryLimit uint64
}

func NewEtcd(cfg *config.Config) *EtcdService {
	return &EtcdService{
		memoryLimit: cfg.Etcd.MemoryLimitMB,
	}
}

func (s *EtcdService) Name() string           { return "etcd" }
func (s *EtcdService) Dependencies() []string { return []string{} }

func (s *EtcdService) Run(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
	defer close(stopped)

	// Check to see if we should run as a systemd run or directly as a binary.
	runningAsSvc := os.Getenv("INVOCATION_ID") != ""

	// Get the path to the etcd binary based on the MicroShift binary location.
	microshiftExecPath, err := os.Executable()
	if err != nil {
		return fmt.Errorf("%v failed to get exec path: %v", s.Name(), err)
	}
	etcdPath := filepath.Join(filepath.Dir(microshiftExecPath), "microshift-etcd")
	// Not running the etcd binary directly, the proper etcd arguments
	// are handled in etcd/cmd/microshift-etcd/run.go.
	args := []string{}

	// If we're launching MicroShift as a service, we need to do the
	// same with etcd, so wrap it in a transient systemd-unit that's
	// tied to the MicroShift service lifetime.
	var exe string
	if runningAsSvc {
		if err := stopMicroshiftEtcdScopeIfExists(); err != nil {
			return err
		}

		args = append(args,
			"--uid=root",
			"--scope",
			"--collect",
			"--unit", "microshift-etcd",
			"--property", "Before=microshift.service",
			"--property", "BindsTo=microshift.service",
		)

		if s.memoryLimit > 0 {
			args = append(args, "--property", fmt.Sprintf("MemoryHigh=%vM", s.memoryLimit))
		}

		args = append(args, etcdPath)

		exe = "systemd-run"
	} else {
		exe = etcdPath
	}
	args = append(args, "run")
	// Not using context as canceling ctx sends SIGKILL to process
	klog.Infof("starting etcd via %s with args %v", exe, args)
	cmd := exec.Command(exe, args...)

	wd, err := os.Getwd()
	if err != nil {
		return fmt.Errorf("%s failed to get workdir: %v", s.Name(), err)
	}
	cmd.Dir = wd
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err = cmd.Start(); err != nil {
		return fmt.Errorf("%s failed to start: %v", s.Name(), err)
	}

	// Handle microshift-etcd termination before microshift process exits
	go func() {
		if err := cmd.Wait(); err != nil {
			klog.Warningf("%v failed waiting on process to finish: %+v", s.Name(), err)
		}
		klog.Infof("%v process quit: %v", s.Name(), cmd.ProcessState.String())

		if !errors.Is(ctx.Err(), context.Canceled) {
			// Exit microshift to trigger microshift-etcd restart
			klog.Warning("microshift-etcd process terminated prematurely, restarting MicroShift")
			os.Exit(0)
		} else {
			klog.Info("MicroShift is mid shutdown - ignoring etcd termination")
		}
	}()

	// Ensures microshift-etcd unit stopped after microshift
	defer func() {
		klog.Info("stopping microshift-etcd")
		cmd := exec.Command("systemctl", "stop", "microshift-etcd.scope", "--no-block")

		if out, err := cmd.CombinedOutput(); err != nil {
			klog.ErrorS(err, "failed to stop microshift-etcd", "output", string(out))
			return
		}
	}()

	if err := checkIfEtcdIsReady(ctx); err != nil {
		return err
	}
	klog.Info("etcd is ready!")
	close(ready)

	// Wait for MicroShift to be done
	<-ctx.Done()
	return ctx.Err()
}

func stopMicroshiftEtcdScopeIfExists() error {
	// There are several codes that systemctl can return like
	// 0 - unit is active, 3 - unit is not active, 4 - no such unit.
	// Because microshift-etcd.scope is transient unit it's either active or doesn't exist,
	// just check for active (existing) to simplify procedure.
	statusCmd := exec.Command("systemctl", "status", "microshift-etcd.scope")
	if err := statusCmd.Run(); err != nil {
		//nolint:nilerr
		return nil
	}

	klog.InfoS("microshift-etcd.scope is already active - stopping")
	stopCmd := exec.Command("systemctl", "stop", "microshift-etcd.scope")
	if out, err := stopCmd.CombinedOutput(); err != nil {
		klog.ErrorS(err, "failed to stop microshift-etcd", "output", string(out))
		return err
	}
	return nil
}

func checkIfEtcdIsReady(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, etcdReadinessTimeout)
	defer cancel()

	certsDir := cryptomaterial.CertsDirectory(config.DataDir)
	clientCertDir := cryptomaterial.EtcdAPIServerClientCertDir(certsDir)
	clientCert, err := tls.LoadX509KeyPair(cryptomaterial.ClientCertPath(clientCertDir), cryptomaterial.ClientKeyPath(clientCertDir))
	if err != nil {
		return fmt.Errorf("load etcd readiness client certificate: %w", err)
	}
	roots, err := tlsutil.NewCertPool([]string{cryptomaterial.CACertPath(cryptomaterial.EtcdSignerDir(certsDir))})
	if err != nil {
		return fmt.Errorf("load etcd readiness CA: %w", err)
	}

	return waitForEtcdReady(ctx, etcdReadinessEndpoint, &tls.Config{
		MinVersion:   tls.VersionTLS12,
		RootCAs:      roots,
		Certificates: []tls.Certificate{clientCert},
	})
}

func waitForEtcdReady(ctx context.Context, endpoint string, tlsConfig *tls.Config) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	// Use the same connection for both RPCs. clientv3.Status dials a separate
	// connection and its retry interceptor can keep retrying a failed RPC.
	conn, err := grpc.NewClient("passthrough:///"+endpoint,
		grpc.WithTransportCredentials(credentials.NewTLS(tlsConfig)),
		grpc.WithDisableRetry(),
		grpc.WithConnectParams(grpc.ConnectParams{
			Backoff: backoff.Config{
				BaseDelay:  etcdReadinessRetryInterval,
				Multiplier: 1,
				MaxDelay:   etcdReadinessRetryInterval,
			},
			MinConnectTimeout: etcdReadinessAttemptTimeout,
		}),
	)
	if err != nil {
		return fmt.Errorf("create etcd readiness client for %s: %w", endpoint, err)
	}
	defer func() {
		if err := conn.Close(); err != nil {
			klog.V(2).InfoS("Failed to close etcd readiness connection", "endpoint", endpoint, "err", err)
		}
	}()

	maintenance := etcdpb.NewMaintenanceClient(conn)
	kv := etcdpb.NewKVClient(conn)
	return pollEtcdReadiness(ctx, endpoint, func(ctx context.Context) error {
		return probeEtcdReadiness(ctx, maintenance, kv)
	})
}

func pollEtcdReadiness(ctx context.Context, endpoint string, probe func(context.Context) error) error {
	for {
		attemptCtx, cancel := context.WithTimeout(ctx, etcdReadinessAttemptTimeout)
		err := probe(attemptCtx)
		cancel()
		if err == nil {
			return nil
		}

		klog.V(2).Infof("etcd at %s is not ready yet: %v", endpoint, err)
		timer := time.NewTimer(etcdReadinessRetryInterval)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
		}
		if ctx.Err() != nil {
			return fmt.Errorf("waiting for etcd at %s: %w (last probe: %v)", endpoint, ctx.Err(), err)
		}
	}
}

func probeEtcdReadiness(ctx context.Context, maintenance etcdpb.MaintenanceClient, kv etcdpb.KVClient) error {
	status, err := maintenance.Status(ctx, &etcdpb.StatusRequest{})
	if err != nil {
		return fmt.Errorf("get member status: %w", err)
	}

	// The API server connects to other voting members when the local member is a learner.
	if status.IsLearner {
		return nil
	}

	if _, err := kv.Range(ctx, &etcdpb.RangeRequest{Key: []byte("health"), Serializable: false}); err != nil {
		return fmt.Errorf("get linearizable health key: %w", err)
	}
	return nil
}
