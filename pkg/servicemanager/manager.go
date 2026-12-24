package servicemanager

import (
	"context"
	"errors"
	"fmt"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"

	"github.com/openshift/microshift/pkg/servicemanager/startuprecorder"
	"github.com/openshift/microshift/pkg/util/sigchannel"
	"k8s.io/klog/v2"
)

const (
	runInProgress uint32 = iota
	runSucceeded
	runUnsuccessful
)

type serviceRun struct {
	done    <-chan struct{}
	cancel  context.CancelFunc
	ready   <-chan struct{}
	stopped <-chan struct{}
	outcome atomic.Uint32 // Published when Run returns, before canceling for teardown.
}

func (run *serviceRun) isReady() bool {
	if !sigchannel.IsClosed(run.ready) {
		return false
	}
	canceled := sigchannel.IsClosed(run.done)
	switch run.outcome.Load() {
	case runSucceeded:
		// A ready one-shot remains ready while it tears down and after it exits.
		return true
	case runInProgress:
		return !canceled
	default:
		return false
	}
}

type ServiceManager struct {
	name string
	deps []string

	services   []Service
	serviceMap map[string]Service
	startRec   *startuprecorder.StartupRecorder

	errChan chan error

	stopMu sync.Mutex // Serializes scoped stops and protects runs.
	runs   map[string]*serviceRun
}

func NewServiceManager(startRec *startuprecorder.StartupRecorder) *ServiceManager {
	return &ServiceManager{
		name: "service-manager",
		deps: []string{},

		services:   []Service{},
		serviceMap: make(map[string]Service),
		startRec:   startRec,
		errChan:    make(chan error, 1),
	}
}

func (s *ServiceManager) Name() string           { return s.name }
func (s *ServiceManager) Dependencies() []string { return s.deps }

func (s *ServiceManager) ErrChan() <-chan error { return s.errChan }

func (m *ServiceManager) AddService(s Service) error {
	if s == nil {
		return fmt.Errorf("service must not be <nil>")
	}
	if _, exists := m.serviceMap[s.Name()]; exists {
		return fmt.Errorf("service '%s' added more than once", s.Name())
	}
	for _, dependency := range s.Dependencies() {
		// Enforce that services can only be added after adding their dependencies,
		// i.e. they'll always remain topology sorted. Should we want to relax this
		// constraint later, we can add topo sorting in the Run() step.
		if _, exists := m.serviceMap[dependency]; !exists {
			return fmt.Errorf("dependecy '%s' of service '%s' not yet defined", dependency, s.Name())
		}
	}

	m.services = append(m.services, s)
	m.serviceMap[s.Name()] = s
	return nil
}

// StopAll stops all registered services in reverse dependency order after
// startup is ready. It uses the same cancellation semantics as StopServices.
func (m *ServiceManager) StopAll(ctx context.Context) error {
	return m.stopServices(ctx, nil)
}

// StopServices stops the named services in reverse dependency order, stopping
// independent branches concurrently. The caller supplies the complete stop set;
// no other services are canceled. It can be called after startup is ready.
// If ctx expires, stops already requested continue, but no further services
// are canceled.
func (m *ServiceManager) StopServices(ctx context.Context, names ...string) error {
	if len(names) == 0 {
		return nil
	}
	return m.stopServices(ctx, names)
}

// A nil names slice selects all services.
func (m *ServiceManager) stopServices(ctx context.Context, names []string) error {
	if !m.stopMu.TryLock() {
		return fmt.Errorf("a service stop is already in progress")
	}
	defer m.stopMu.Unlock()
	if m.runs == nil {
		return fmt.Errorf("services are not ready")
	}

	pending, ready, err := m.buildStopPlan(names)
	if err != nil {
		return err
	}

	// An unselected or already stopped service needs no cancellation, but must
	// still wait for its dependents before unblocking its own prerequisites.
	finish := func(name string) {
		state := pending[name]
		delete(pending, name)
		for _, prerequisite := range state.prerequisites {
			next := pending[prerequisite]
			next.dependents--
			pending[prerequisite] = next
			if next.dependents == 0 {
				ready = append(ready, prerequisite)
			}
		}
	}

	// Each service can report completion once, even if the caller has timed out.
	completed := make(chan string, len(pending))
	for len(pending) > 0 {
		for len(ready) > 0 {
			last := len(ready) - 1
			name := ready[last]
			ready = ready[:last]
			run := m.runs[name]
			if !pending[name].selected || sigchannel.IsClosed(run.stopped) {
				finish(name)
				continue
			}
			if err := ctx.Err(); err != nil {
				return fmt.Errorf("stopping service %q: %w", name, err)
			}
			klog.InfoS("SERVICE STOPPING", "service", name)
			run.cancel()
			go func() {
				select {
				case <-run.stopped:
					completed <- name
				case <-ctx.Done():
				}
			}()
		}
		if len(pending) == 0 {
			break
		}
		select {
		case name := <-completed:
			finish(name)
		case <-ctx.Done():
			for name, state := range pending {
				if state.dependents == 0 && !sigchannel.IsClosed(m.runs[name].stopped) {
					return fmt.Errorf("stopping service %q: %w", name, ctx.Err())
				}
			}
			return fmt.Errorf("stopping services: %w", ctx.Err())
		}
	}
	return nil
}

type stopState struct {
	prerequisites []string
	dependents    int
	selected      bool
}

func (m *ServiceManager) buildStopPlan(names []string) (map[string]stopState, []string, error) {
	pending := make(map[string]stopState, len(m.services))
	for _, service := range m.services {
		prerequisites := service.Dependencies()
		pending[service.Name()] = stopState{prerequisites: prerequisites, selected: names == nil}
		for _, name := range prerequisites {
			state := pending[name]
			state.dependents++
			pending[name] = state
		}
	}
	for _, name := range names {
		state, ok := pending[name]
		if !ok {
			return nil, nil, fmt.Errorf("unknown service %q", name)
		}
		state.selected = true
		pending[name] = state
	}

	ready := make([]string, 0, len(pending))
	for name, state := range pending {
		if state.dependents == 0 {
			ready = append(ready, name)
		}
	}
	return pending, ready, nil
}

func (m *ServiceManager) Run(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
	defer close(stopped)

	m.startRec.ServiceCount = len(m.services)
	runs := make(map[string]*serviceRun, len(m.services))
	boot := make([]*serviceRun, 0, len(m.services))

	// AddService registers services in dependency order. Each run waits on its
	// own prerequisites so a blocked branch does not delay unrelated services.
	for _, service := range m.services {
		dependencies := service.Dependencies()
		prerequisites := make([]*serviceRun, len(dependencies))
		for i, dependency := range dependencies {
			prerequisites[i] = runs[dependency]
		}
		run := m.asyncRun(ctx, service, prerequisites)
		runs[service.Name()] = run
		boot = append(boot, run)
	}

	if bootDependenciesReady(ctx, boot) {
		m.stopMu.Lock()
		m.runs = runs
		m.stopMu.Unlock()
		close(ready)
	}
	for _, run := range boot {
		<-run.stopped
	}
	return ctx.Err()
}

func bootDependenciesReady(ctx context.Context, prerequisites []*serviceRun) bool {
	for _, prerequisite := range prerequisites {
		select {
		case <-ctx.Done():
			return false
		case <-prerequisite.ready:
		case <-prerequisite.stopped:
			if !prerequisite.isReady() {
				return false
			}
		}
	}
	// An earlier dependency can fail while we wait for a later one. Check
	// all of them again, accepting successfully completed one-shot runs.
	for _, prerequisite := range prerequisites {
		if !prerequisite.isReady() {
			return false
		}
	}
	// Prefer cancellation even if a readiness channel was closed too.
	return ctx.Err() == nil
}

func (m *ServiceManager) asyncRun(parent context.Context, service Service, prerequisites []*serviceRun) *serviceRun {
	ctx, cancel := context.WithCancel(parent)
	ready, runnerStopped, stopped := make(chan struct{}), make(chan struct{}), make(chan struct{})
	run := &serviceRun{done: ctx.Done(), cancel: cancel, ready: ready, stopped: stopped}
	name := service.Name()

	klog.WithMicroshiftLoggerComponent(name, func() {
		go func() {
			defer close(stopped)
			defer cancel()
			if !bootDependenciesReady(ctx, prerequisites) {
				return
			}
			klog.InfoS("SERVICE STARTING", "service", name)
			start := time.Now()
			go func() {
				select {
				case <-ready:
				case <-stopped:
					if !sigchannel.IsClosed(ready) {
						return
					}
				}
				m.startRec.ServiceReady(name, service.Dependencies(), start)
			}()

			var err error
			defer func() {
				r := recover()
				if r != nil {
					err = fmt.Errorf("panicked: %v", r)
					klog.Errorf("%s panicked: %v trace: %s.", name, r, debug.Stack())
				}
				if err == nil && ctx.Err() == nil {
					run.outcome.Store(runSucceeded)
				} else {
					run.outcome.Store(runUnsuccessful)
				}
				waitForTeardown := r == nil && !sigchannel.IsClosed(runnerStopped)
				failed := err != nil && !errors.Is(err, context.Canceled)
				if failed || waitForTeardown {
					cancel()
				}
				if failed {
					klog.ErrorS(err, "SERVICE FAILED - stopping MicroShift", "service", name, "since-start", time.Since(start))
					// One failure is enough to trigger shutdown. Other failures
					// must not block teardown while the first is handled.
					select {
					case m.errChan <- fmt.Errorf("service %q failed: %w", name, err):
					default:
					}
				}
				if waitForTeardown {
					<-runnerStopped
				}
				if !failed {
					klog.InfoS("SERVICE COMPLETED", "service", name, "since-start", time.Since(start))
				}
				klog.InfoS("SERVICE STOPPED", "service", name, "since-start", time.Since(start))
			}()
			err = service.Run(ctx, ready, runnerStopped)
		}()
	})
	return run
}
