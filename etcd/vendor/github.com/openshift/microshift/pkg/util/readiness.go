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
	"sync"

	"k8s.io/klog/v2"
)

// RunWithReadiness keeps the command on the runner's goroutine so its panic
// reaches ServiceManager. A startup failure cancels the command, but cannot
// cause the runner to return before the command and startup work have exited.
func RunWithReadiness(ctx context.Context, name string, ready chan<- struct{}, run func(context.Context) error, check func(context.Context) error, extraChecks ...func(context.Context) error) (err error) {
	ctx, cancel := context.WithCancel(ctx)
	startupDone := make(chan struct{})
	startupFailed := make(chan error, 1)
	defer func() {
		cancel()
		<-startupDone
		select {
		case startupErr := <-startupFailed:
			if err == nil || errors.Is(err, context.Canceled) {
				err = startupErr
			} else {
				err = errors.Join(err, startupErr)
			}
		default:
		}
	}()

	go func() {
		defer close(startupDone)
		runCheck := func(check func(context.Context) error) {
			if err := check(ctx); err != nil && ctx.Err() == nil {
				select {
				case startupFailed <- err:
					cancel()
					klog.Errorf("%s startup failed: %v", name, err)
				default:
				}
			}
		}
		var checks sync.WaitGroup
		for _, extra := range extraChecks {
			checks.Add(1)
			go func() {
				defer checks.Done()
				runCheck(extra)
			}()
		}
		runCheck(check)
		checks.Wait()
		if ctx.Err() == nil {
			close(ready)
			klog.Infof("%s is ready", name)
		}
	}()

	return run(ctx)
}
