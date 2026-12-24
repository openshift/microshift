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
package util

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
)

func TestRunWithReadinessEarlyExit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ready := make(chan struct{})
		probeStarted := make(chan struct{})
		probeStopped := make(chan struct{})
		commandErr := errors.New("command exited")
		err := RunWithReadiness(context.Background(), "test", ready, func(context.Context) error {
			<-probeStarted
			return commandErr
		}, func(ctx context.Context) error {
			close(probeStarted)
			<-ctx.Done()
			close(probeStopped)
			return nil // A successful response that arrives after cancellation is too late.
		})
		if err != commandErr {
			t.Fatalf("returned %v, want %v", err, commandErr)
		}
		select {
		case <-probeStopped:
		default:
			t.Fatal("returned before probe stopped")
		}
		select {
		case <-ready:
			t.Fatal("reported ready after the command exited")
		default:
		}
	})
}

func TestRunWithReadinessProbeFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ready := make(chan struct{})
		probeErr := errors.New("health check failed")
		err := RunWithReadiness(context.Background(), "test", ready, func(ctx context.Context) error {
			<-ctx.Done()
			return ctx.Err()
		}, func(context.Context) error {
			return probeErr
		})
		if err != probeErr {
			t.Fatalf("returned %v, want %v", err, probeErr)
		}
		select {
		case <-ready:
			t.Fatal("reported ready despite probe failure")
		default:
		}
	})
}

func TestRunWithReadinessStartupFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ready := make(chan struct{})
		failAssets := make(chan struct{})
		finishCommand := make(chan struct{})
		commandCanceled := make(chan struct{})
		result := make(chan error, 1)
		assetErr := errors.New("asset apply failed")
		commandErr := errors.New("command shutdown failed")
		go func() {
			result <- RunWithReadiness(context.Background(), "test", ready, func(ctx context.Context) error {
				<-ctx.Done()
				close(commandCanceled)
				<-finishCommand
				return commandErr
			}, func(context.Context) error {
				return nil
			}, func(context.Context) error {
				<-failAssets
				return assetErr
			})
		}()
		synctest.Wait()
		select {
		case <-ready:
			t.Error("reported ready before asset apply finished")
		default:
		}
		close(failAssets)
		<-commandCanceled
		synctest.Wait()
		select {
		case <-result:
			t.Error("returned before command stopped")
		default:
		}
		close(finishCommand)
		if !t.Failed() {
			if err := <-result; !errors.Is(err, assetErr) || !errors.Is(err, commandErr) {
				t.Errorf("returned %v, want both asset and command failure", err)
			}
		}
		select {
		case <-ready:
			t.Error("reported ready despite asset apply failure")
		default:
		}
	})
}

func TestRunWithReadinessCommandPanic(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		probeStopped := make(chan struct{})
		panicValue := errors.New("command panicked")
		defer func() {
			if got := recover(); got != panicValue {
				t.Errorf("recovered %v, want %v", got, panicValue)
			}
			select {
			case <-probeStopped:
			default:
				t.Error("propagated panic before probe stopped")
			}
		}()
		_ = RunWithReadiness(context.Background(), "test", make(chan struct{}), func(context.Context) error {
			panic(panicValue)
		}, func(ctx context.Context) error {
			<-ctx.Done()
			close(probeStopped)
			return ctx.Err()
		})
	})
}
