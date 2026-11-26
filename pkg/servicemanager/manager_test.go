package servicemanager

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/openshift/microshift/pkg/servicemanager/startuprecorder"
	"github.com/openshift/microshift/pkg/util/sigchannel"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type serviceTest struct {
	service Service
	out     error
}
type serviceGraphTest []serviceTest

func TestAddService(t *testing.T) {
	var tests = []serviceGraphTest{
		{
			serviceTest{service: nil, out: errors.New("service must not be <nil>")},
		},
		{
			serviceTest{service: NewGenericService("foo", nil, nil), out: nil},
		},
		{
			serviceTest{service: NewGenericService("foo", nil, nil), out: nil},
			serviceTest{service: NewGenericService("bar", []string{"foo"}, nil), out: nil},
		},
		{
			serviceTest{service: NewGenericService("foo", nil, nil), out: nil},
			serviceTest{service: NewGenericService("foo", nil, nil), out: errors.New("service 'foo' added more than once")},
		},
		{
			serviceTest{service: NewGenericService("bar", []string{"foo"}, nil), out: errors.New("dependecy 'foo' of service 'bar' not yet defined")},
			serviceTest{service: NewGenericService("foo", nil, nil), out: nil},
		},
	}

	for _, test := range tests {
		s := startuprecorder.New()
		m := NewServiceManager(s)
		for _, servicetest := range test {
			got := "<nil>"
			if err := m.AddService(servicetest.service); err != nil {
				got = err.Error()
			}
			want := "<nil>"
			if err := servicetest.out; err != nil {
				want = err.Error()
			}
			if want != got {
				t.Errorf("got: %v; want: %v", got, want)
			}
		}
	}
}

func TestRunToCompletion(t *testing.T) {
	var wg sync.WaitGroup
	defer wg.Wait()

	var runToCompletionFunc = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)

		<-time.After(time.Second)
		close(ready)
		<-time.After(time.Second)
		wg.Done()

		return nil
	}

	s := startuprecorder.New()
	m := NewServiceManager(s)
	assert.NoError(t, m.AddService(NewGenericService("foo", nil, runToCompletionFunc)))
	assert.NoError(t, m.AddService(NewGenericService("bar", []string{"foo"}, runToCompletionFunc)))
	wg.Add(2)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	ready, stopped := make(chan struct{}), make(chan struct{})
	if err := m.Run(ctx, ready, stopped); err != nil {
		t.Errorf("error running %s: %v", m.Name(), err)
	}
	if !sigchannel.IsClosed(ready) {
		t.Errorf("ready channel not closed after completing service manager")
	}
	if !sigchannel.IsClosed(stopped) {
		t.Errorf("stopped channel not closed after completing service manager")
	}
}

func TestRunCancellation(t *testing.T) {
	var wg sync.WaitGroup
	defer wg.Wait()

	var runToCompletionFunc = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)

		<-time.After(time.Second)
		close(ready)
		<-ctx.Done()
		wg.Done()

		return nil
	}

	s := startuprecorder.New()
	m := NewServiceManager(s)
	assert.NoError(t, m.AddService(NewGenericService("foo", nil, runToCompletionFunc)))
	assert.NoError(t, m.AddService(NewGenericService("bar", []string{"foo"}, runToCompletionFunc)))
	wg.Add(2)

	ctx, cancel := context.WithCancel(context.Background())
	ready, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		assert.Error(t, m.Run(ctx, ready, stopped))
	}()

	select {
	case <-ready:
	case <-time.After(time.Second * 5):
		t.Fatalf("timeout waiting for %s to become ready", m.Name())
	}

	cancel()
}

func TestStopServices(t *testing.T) {
	for _, tc := range []struct {
		name  string
		all   bool
		abort bool
	}{
		{name: "ordered stop"},
		{name: "stop all in order", all: true},
		{name: "cancellation while waiting for dependent", abort: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := NewServiceManager(startuprecorder.New())
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			dependentCanceled, releaseDependent := make(chan struct{}), make(chan struct{})
			finishDependent := sync.OnceFunc(func() { close(releaseDependent) })

			var prerequisiteCtx, unrelatedCtx context.Context
			recordContext := func(dst *context.Context) RunFunc {
				return func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
					defer close(stopped)
					*dst = ctx
					close(ready)
					<-ctx.Done()
					return ctx.Err()
				}
			}
			defer cancel()
			require.NoError(t, m.AddService(NewGenericService("prerequisite", nil, recordContext(&prerequisiteCtx))))
			require.NoError(t, m.AddService(NewGenericService("dependent", []string{"prerequisite"}, func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
				defer close(stopped)
				close(ready)
				<-ctx.Done()
				close(dependentCanceled)
				<-releaseDependent
				return ctx.Err()
			})))
			require.NoError(t, m.AddService(NewGenericService("unrelated", nil, recordContext(&unrelatedCtx))))

			ready, stopped := make(chan struct{}), make(chan struct{})
			go func() { _ = m.Run(ctx, ready, stopped) }()
			defer func() {
				cancel()
				finishDependent()
				select {
				case <-stopped:
				case <-time.After(5 * time.Second):
					t.Error("timed out waiting for manager shutdown")
				}
			}()

			select {
			case <-ready:
			case <-ctx.Done():
				t.Fatal("timed out waiting for manager readiness")
			}
			stopCtx, cancelStop := context.WithCancel(ctx)
			defer cancelStop()
			result := make(chan error, 1)
			go func() {
				if tc.all {
					result <- m.StopAll(stopCtx)
					return
				}
				result <- m.StopServices(stopCtx, "prerequisite", "dependent")
			}()

			select {
			case <-dependentCanceled:
			case <-ctx.Done():
				t.Fatal("timed out waiting for dependent cancellation")
			}
			require.NoError(t, prerequisiteCtx.Err(), "prerequisite canceled before dependent teardown")
			if tc.abort {
				cancelStop()
			} else {
				finishDependent()
			}

			select {
			case err := <-result:
				if tc.abort {
					require.ErrorIs(t, err, context.Canceled)
					require.ErrorContains(t, err, `"dependent"`)
					require.NoError(t, prerequisiteCtx.Err(), "prerequisite canceled after stop was aborted")
				} else {
					require.NoError(t, err)
					require.ErrorIs(t, prerequisiteCtx.Err(), context.Canceled)
				}
			case <-ctx.Done():
				t.Fatal("timed out waiting for scoped stop")
			}
			if tc.all {
				require.ErrorIs(t, unrelatedCtx.Err(), context.Canceled)
			} else {
				require.NoError(t, unrelatedCtx.Err(), "service outside the stop set was canceled")
			}
		})
	}
}

func TestStopAllParallel(t *testing.T) {
	m := NewServiceManager(startuprecorder.New())
	runCtx, cancelRun := context.WithCancel(t.Context())
	defer cancelRun()
	stopCtx, cancelStop := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancelStop()

	add := func(name string, deps []string, release <-chan struct{}) <-chan context.Context {
		started := make(chan context.Context, 1)
		require.NoError(t, m.AddService(NewGenericService(name, deps, func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
			defer close(stopped)
			started <- ctx
			close(ready)
			<-ctx.Done()
			if release != nil {
				select {
				case <-release:
				case <-runCtx.Done():
				}
			}
			return ctx.Err()
		})))
		return started
	}
	shared := add("shared", nil, nil)
	independent := add("independent", nil, nil)
	require.NoError(t, m.AddService(NewGenericService("initializer", []string{"shared"}, func(_ context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		close(stopped)
		close(ready)
		return nil
	})))
	releaseFast, releaseSlow := make(chan struct{}), make(chan struct{})
	fast := add("fast", []string{"independent", "shared"}, releaseFast)
	slow := add("slow", []string{"initializer"}, releaseSlow)

	ready, stopped := make(chan struct{}), make(chan struct{})
	go func() { _ = m.Run(runCtx, ready, stopped) }()
	defer func() {
		cancelRun()
		select {
		case <-stopped:
		case <-time.After(5 * time.Second):
			t.Error("timed out waiting for manager shutdown")
		}
	}()
	waitFor := func(event <-chan struct{}, description string) {
		t.Helper()
		select {
		case <-event:
		case <-stopCtx.Done():
			t.Fatalf("timed out waiting for %s", description)
		}
	}
	waitFor(ready, "manager readiness")
	sharedCtx, independentCtx := <-shared, <-independent
	fastCtx, slowCtx := <-fast, <-slow
	result := make(chan error, 1)
	go func() { result <- m.StopAll(stopCtx) }()

	// Both leaves must get cancellation before either finishes teardown.
	waitFor(fastCtx.Done(), "fast service cancellation")
	waitFor(slowCtx.Done(), "slow service cancellation")
	require.NoError(t, independentCtx.Err(), "fast service is still tearing down")
	require.NoError(t, sharedCtx.Err(), "both branches are still tearing down")

	close(releaseFast)
	waitFor(independentCtx.Done(), "independent prerequisite cancellation")
	require.NoError(t, sharedCtx.Err(), "the slow branch still needs the shared prerequisite through the initializer")
	close(releaseSlow)

	select {
	case err := <-result:
		require.NoError(t, err)
	case <-stopCtx.Done():
		t.Fatal("timed out waiting for StopAll")
	}
	require.ErrorIs(t, sharedCtx.Err(), context.Canceled)
}

func TestRunToServiceCrash(t *testing.T) {
	var wg sync.WaitGroup
	defer wg.Wait()

	var waitForContext = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)
		close(ready)
		<-ctx.Done()
		wg.Done()
		return nil
	}

	var runAndPanic = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)
		close(ready)
		<-time.After(time.Second)
		wg.Done()
		return errors.New("I'm crashing")
	}

	s := startuprecorder.New()
	m := NewServiceManager(s)
	assert.NoError(t, m.AddService(NewGenericService("foo", nil, waitForContext)))
	assert.NoError(t, m.AddService(NewGenericService("bar-crash", []string{"foo"}, runAndPanic)))
	wg.Add(2)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cancelOnError(cancel, m.ErrChan(), ctx)

	ready, stopped := make(chan struct{}), make(chan struct{})
	if err := m.Run(ctx, ready, stopped); err == nil {
		t.Errorf("an error from bar-crash was expected %s: %v", m.Name(), err)
	}

	if !sigchannel.IsClosed(ready) {
		t.Errorf("ready channel not closed after completing service manager")
	}

	if !sigchannel.IsClosed(stopped) {
		t.Errorf("stopped channel not closed after completing service manager")
	}
}

func cancelOnError(cancel context.CancelFunc, errChan <-chan error, ctx context.Context) {
	go func() {
		select {
		case <-errChan:
			cancel()
		case <-ctx.Done():
		}
	}()
}

func TestRunToServicePanic(t *testing.T) {
	var wg sync.WaitGroup
	defer wg.Wait()

	var waitForContext = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)
		close(ready)
		<-ctx.Done()
		wg.Done()
		return nil
	}

	var runAndCrash = func(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
		defer close(stopped)
		close(ready)
		<-time.After(time.Second)
		wg.Done()
		panic("I'm in panic")
	}

	s := startuprecorder.New()
	m := NewServiceManager(s)
	assert.NoError(t, m.AddService(NewGenericService("foo", nil, waitForContext)))
	assert.NoError(t, m.AddService(NewGenericService("bar-panic", []string{"foo"}, runAndCrash)))
	wg.Add(2)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	cancelOnError(cancel, m.ErrChan(), ctx)

	ready, stopped := make(chan struct{}), make(chan struct{})
	if err := m.Run(ctx, ready, stopped); err == nil {
		t.Errorf("an error from bar-panic was expected %s: %v", m.Name(), err)
	}

	if !sigchannel.IsClosed(ready) {
		t.Errorf("ready channel not closed after completing service manager")
	}

	if !sigchannel.IsClosed(stopped) {
		t.Errorf("stopped channel not closed after completing service manager")
	}
}
