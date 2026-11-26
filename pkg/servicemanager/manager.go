package servicemanager

import (
	"context"
	"errors"
	"fmt"
	"runtime/debug"
	"sync"
	"time"

	"github.com/openshift/microshift/pkg/servicemanager/startuprecorder"
	"github.com/openshift/microshift/pkg/util/sigchannel"
	"k8s.io/klog/v2"
)

type serviceRun struct {
	cancel  context.CancelFunc
	stopped <-chan struct{}
}

type ServiceManager struct {
	name string
	deps []string

	services   []Service
	serviceMap map[string]Service
	startRec   *startuprecorder.StartupRecorder

	errChan chan error

	stopMu sync.Mutex // Serializes scoped stops and protects runs.
	runs   map[string]serviceRun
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

	type stopState struct {
		prerequisites []string
		dependents    int
		selected      bool
	}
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
			return fmt.Errorf("unknown service %q", name)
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

func (m *ServiceManager) Run(ctx context.Context, ready chan<- struct{}, stopped chan<- struct{}) error {
	defer close(stopped)

	services := m.services

	m.startRec.ServiceCount = len(services)
	// No need for topological sorting here as long as we enforce order while adding services.
	// services, err := m.topoSort(services)
	// if err != nil {
	// 	fmt.Error("error: %v", err)
	// }

	readyMap := make(map[string]<-chan struct{}, len(services))
	runs := make(map[string]serviceRun, len(services))
	stoppedChannels := make([]<-chan struct{}, 0, len(services))

	for _, service := range services {
		// Compile a list of ready channels of the service's dependencies (if any).
		depsReadyList := make([]<-chan struct{}, 0, len(service.Dependencies()))
		for _, dependency := range service.Dependencies() {
			depsReadyList = append(depsReadyList, readyMap[dependency])
		}

		// Wait until all of the service's dependencies signalled readiness.
		// If the context gets canceled before, return immediately.
		select {
		case <-sigchannel.And(depsReadyList):
		case <-ctx.Done():
			// Wait for all services to stop before returning
			// so MicroShift doesn't quit abruptly
			<-sigchannel.And(stoppedChannels)
			return ctx.Err()
		}

		serviceReady, run := m.asyncRun(ctx, service)
		name := service.Name()
		readyMap[name] = serviceReady
		runs[name] = run
		stoppedChannels = append(stoppedChannels, run.stopped)
	}

	// If we receive readiness signals from all services, signal readiness of manager
	go func() {
		<-sigchannel.And(values(readyMap))
		m.stopMu.Lock()
		m.runs = runs
		m.stopMu.Unlock()
		close(ready)
	}()

	// Stop manager when all services stopped
	<-sigchannel.And(stoppedChannels)
	return ctx.Err()
}

func (m *ServiceManager) asyncRun(ctx context.Context, service Service) (<-chan struct{}, serviceRun) {
	ctx, cancel := context.WithCancel(ctx)
	ready, stopped := make(chan struct{}), make(chan struct{})

	klog.WithMicroshiftLoggerComponent(service.Name(), func() {
		go func() {
			defer cancel()
			defer func() {
				if r := recover(); r != nil {
					klog.Errorf("%s panicked: %s trace: %s.", service.Name(), r, debug.Stack())
					klog.Error("Stopping MicroShift")
					m.errChan <- fmt.Errorf("service %q panicked: %v", service.Name(), r)
					if !sigchannel.IsClosed(stopped) {
						close(stopped)
					}
				}
			}()

			klog.InfoS("SERVICE STARTING", "service", service.Name())
			svcStart := time.Now()
			go func() {
				<-ready
				m.startRec.ServiceReady(service.Name(), service.Dependencies(), svcStart)
			}()
			go func() {
				<-stopped
				klog.InfoS("SERVICE STOPPED", "service", service.Name(), "since-start", time.Since(svcStart))
			}()

			if err := service.Run(ctx, ready, stopped); err != nil && !errors.Is(err, context.Canceled) {
				klog.ErrorS(err, "SERVICE FAILED - stopping MicroShift", "service", service.Name(), "since-start", time.Since(svcStart))
				m.errChan <- fmt.Errorf("service %q failed: %w", service.Name(), err)
			} else {
				klog.InfoS("SERVICE COMPLETED", "service", service.Name(), "since-start", time.Since(svcStart))
			}
		}()
	})
	return ready, serviceRun{cancel: cancel, stopped: stopped}
}

func values(m map[string]<-chan struct{}) []<-chan struct{} {
	values := make([]<-chan struct{}, 0, len(m))
	for _, v := range m {
		values = append(values, v)
	}
	return values
}

//---- topological sorting of directed acyclic graphs via DFS traversal -----

// type markers map[Service]bool

// // Find remaining unmarked nodes and visit them until all nodes are marked.
// func (m *ServiceManager) topoSort(services []Service) ([]Service, error) {
// 	sorted := []Service{}

// 	permanent := make(markers)
// 	temporary := make(markers)

// 	for foundUnmarked := true; foundUnmarked; {
// 		foundUnmarked = false
// 		for _, service := range services {
// 			if !marked(service, permanent) {
// 				if err := m.visit(&sorted, service, permanent, temporary); err != nil {
// 					return nil, err
// 				}
// 				foundUnmarked = true
// 			}
// 		}
// 	}

// 	return sorted, nil
// }

// func mark(service Service, m markers) {
// 	m[service] = true
// }

// func unmark(service Service, m markers) {
// 	delete(m, service)
// }

// func marked(service Service, m markers) bool {
// 	_, ok := m[service]
// 	return ok
// }

// // Recursively visit all of a node's dependencies.
// func (m *ServiceManager) visit(sorted *[]Service, service Service, permanent markers, temporary markers) error {
// 	if marked(service, permanent) {
// 		return nil
// 	}
// 	if marked(service, temporary) {
// 		return fmt.Errorf("detected cyclic dependencies")
// 	}

// 	mark(service, temporary)
// 	for _, name := range service.Dependencies() {
// 		dependency, exists := m.serviceMap[name]
// 		if !exists {
// 			return fmt.Errorf("unknown dependency '%s' for service '%s'", dependency, name)
// 		}
// 		m.visit(sorted, dependency, permanent, temporary)
// 	}
// 	unmark(service, temporary)

// 	mark(service, permanent)
// 	*sorted = append(*sorted, service)

// 	return nil
// }
