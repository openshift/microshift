/*
Copyright © 2026 MicroShift Contributors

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
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"math/big"
	"net"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
	etcdpb "go.etcd.io/etcd/api/v3/etcdserverpb"
	"go.etcd.io/etcd/api/v3/v3rpc/rpctypes"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"
)

func TestEtcdReadinessRecoversWhenVoterStartsServing(t *testing.T) {
	var healthChecks atomic.Int32
	listener, server, clientTLS := newEtcdReadinessTestServer(t, &etcdReadinessTestServer{
		checkRange: func(req *etcdpb.RangeRequest) error {
			if string(req.Key) != "health" || req.Serializable || len(req.RangeEnd) != 0 {
				return status.Error(codes.InvalidArgument, "expected a linearizable get of the health key")
			}
			if healthChecks.Add(1) == 1 {
				return rpctypes.ErrGRPCNoLeader
			}
			return nil
		},
	})
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	result := make(chan error, 1)
	go func() { result <- waitForEtcdReady(ctx, listener.Addr().String(), clientTLS) }()

	// Accept two connections without serving gRPC so the client must reconnect.
	// With default gRPC backoff, a third connection would miss the deadline.
	deadline, _ := ctx.Deadline()
	require.NoError(t, listener.SetDeadline(deadline))
	for range 2 {
		conn, err := listener.Accept()
		require.NoError(t, err)
		require.NoError(t, conn.Close())
	}
	require.NoError(t, listener.SetDeadline(time.Time{}))
	go server.Serve(listener)

	require.NoError(t, <-result)
	require.EqualValues(t, 2, healthChecks.Load())
}

func TestEtcdReadinessAcceptsSlowVoterRead(t *testing.T) {
	var reads atomic.Int32
	listener, server, clientTLS := newEtcdReadinessTestServer(t, &etcdReadinessTestServer{
		checkRange: func(_ *etcdpb.RangeRequest) error {
			reads.Add(1)
			time.Sleep(1500 * time.Millisecond)
			return nil
		},
	})
	go server.Serve(listener)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	require.NoError(t, waitForEtcdReady(ctx, listener.Addr().String(), clientTLS))
	require.EqualValues(t, 1, reads.Load(), "a healthy read taking longer than one second must finish without retrying")
}

func TestEtcdReadinessLearnerSkipsHealthRead(t *testing.T) {
	// No KV service is registered, so the probe succeeds only if it skips Range.
	listener, server, clientTLS := newEtcdReadinessTestServer(t, &etcdReadinessTestServer{learner: true})
	go server.Serve(listener)
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	require.NoError(t, waitForEtcdReady(ctx, listener.Addr().String(), clientTLS))
}

func TestEtcdReadinessCancelsInFlightProbe(t *testing.T) {
	started := make(chan struct{}, 1)
	listener, server, clientTLS := newEtcdReadinessTestServer(t, &etcdReadinessTestServer{
		checkStatus: func(ctx context.Context) error {
			select {
			case started <- struct{}{}:
			default:
			}
			<-ctx.Done()
			return ctx.Err()
		},
	})
	go server.Serve(listener)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	result := make(chan error, 1)
	go func() { result <- waitForEtcdReady(ctx, listener.Addr().String(), clientTLS) }()

	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("etcd status probe never reached the server")
	}
	cancel()
	select {
	case err := <-result:
		require.ErrorIs(t, err, context.Canceled)
	case <-time.After(750 * time.Millisecond):
		t.Fatal("etcd readiness did not promptly return on cancellation")
	}
}

func TestEtcdReadinessBoundsStalledAttemptsAndOverallWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), etcdReadinessTimeout)
		defer cancel()
		var attempts []time.Duration
		started := time.Now()
		err := pollEtcdReadiness(ctx, etcdReadinessEndpoint, func(ctx context.Context) error {
			attemptStarted := time.Now()
			<-ctx.Done()
			attempts = append(attempts, time.Since(attemptStarted))
			return ctx.Err()
		})

		require.ErrorIs(t, err, context.DeadlineExceeded)
		require.ErrorContains(t, err, etcdReadinessEndpoint)
		require.Greater(t, len(attempts), 1, "a stalled RPC must not consume the entire readiness budget")
		require.Equal(t, 10*time.Second, attempts[0])
		require.Less(t, attempts[len(attempts)-1], 10*time.Second, "the overall deadline must cap the final attempt")
		require.Equal(t, time.Minute, time.Since(started))
	})
}

type etcdReadinessTestServer struct {
	etcdpb.UnimplementedMaintenanceServer
	etcdpb.UnimplementedKVServer

	learner     bool
	checkStatus func(context.Context) error
	checkRange  func(*etcdpb.RangeRequest) error
}

func (s *etcdReadinessTestServer) Status(ctx context.Context, _ *etcdpb.StatusRequest) (*etcdpb.StatusResponse, error) {
	if s.checkStatus != nil {
		if err := s.checkStatus(ctx); err != nil {
			return nil, err
		}
	}
	return &etcdpb.StatusResponse{IsLearner: s.learner}, nil
}

func (s *etcdReadinessTestServer) Range(_ context.Context, req *etcdpb.RangeRequest) (*etcdpb.RangeResponse, error) {
	if err := s.checkRange(req); err != nil {
		return nil, err
	}
	return &etcdpb.RangeResponse{}, nil
}

func newEtcdReadinessTestServer(t *testing.T, service *etcdReadinessTestServer) (*net.TCPListener, *grpc.Server, *tls.Config) {
	t.Helper()
	loopback := net.IPv4(127, 0, 0, 1)
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	require.NoError(t, err)
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		IPAddresses:           []net.IP{loopback},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, key.Public(), key)
	require.NoError(t, err)
	cert, err := x509.ParseCertificate(der)
	require.NoError(t, err)
	roots := x509.NewCertPool()
	roots.AddCert(cert)
	certificates := []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key, Leaf: cert}}

	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: loopback})
	require.NoError(t, err)
	t.Cleanup(func() { _ = listener.Close() })
	server := grpc.NewServer(grpc.Creds(credentials.NewTLS(&tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: certificates,
		ClientCAs:    roots,
		ClientAuth:   tls.RequireAndVerifyClientCert,
	})))
	t.Cleanup(server.Stop)
	etcdpb.RegisterMaintenanceServer(server, service)
	if service.checkRange != nil {
		etcdpb.RegisterKVServer(server, service)
	}

	return listener, server, &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: roots, Certificates: certificates}
}
