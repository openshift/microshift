package assets

import (
	"testing"
	"testing/synctest"
	"time"

	"k8s.io/client-go/rest"
)

func TestBootstrapCRDClientAllowsInitialBatch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := newBootstrapCRDClient(&rest.Config{Host: "https://localhost"})
		limiter := client.RESTClient().GetRateLimiter()
		start := time.Now()
		for range 2 * len(crds) {
			if err := limiter.Wait(t.Context()); err != nil {
				t.Fatal(err)
			}
		}
		if delay := time.Since(start); delay != 0 {
			t.Fatalf("GET plus CREATE or UPDATE for each built-in CRD was throttled by %s", delay)
		}

		for i := 2 * len(crds); i < bootstrapCRDBurst; i++ {
			if err := limiter.Wait(t.Context()); err != nil {
				t.Fatal(err)
			}
		}
		if err := limiter.Wait(t.Context()); err != nil {
			t.Fatal(err)
		}
		if delay := time.Since(start); delay != 200*time.Millisecond {
			t.Fatalf("expected one 200 ms wait after the burst, waited %s", delay)
		}
	})
}
