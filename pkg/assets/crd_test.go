package assets

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
	apiextclientv1 "k8s.io/apiextensions-apiserver/pkg/client/clientset/clientset/typed/apiextensions/v1"
	"k8s.io/client-go/rest"
	restfake "k8s.io/client-go/rest/fake"
)

func TestWaitForCrdsEstablishedPreservesPollError(t *testing.T) {
	for _, tc := range []struct {
		name        string
		cancelEarly bool
		want        error
	}{
		{name: "establishment timeout", want: context.DeadlineExceeded},
		{name: "shutdown", cancelEarly: true, want: context.Canceled},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				transport := restfake.CreateHTTPClient(func(*http.Request) (*http.Response, error) {
					if tc.cancelEarly {
						cancel()
					}
					return &http.Response{
						StatusCode: http.StatusOK,
						Header:     http.Header{"Content-Type": {"application/json"}},
						Body: io.NopCloser(strings.NewReader(`{
							"apiVersion": "apiextensions.k8s.io/v1",
							"kind": "CustomResourceDefinition",
							"status": {"conditions": [{"type": "Established", "status": "False"}]}
						}`)),
					}, nil
				})
				client, err := apiextclientv1.NewForConfigAndClient(&rest.Config{Host: "https://localhost"}, transport)
				require.NoError(t, err)

				err = waitForCrdsEstablished(ctx, client)
				require.ErrorIs(t, err, tc.want)
				require.ErrorContains(t, err, "rangeallocations")
				if !tc.cancelEarly {
					require.NoError(t, ctx.Err(), "a CRD can time out even when startup is still active")
				}
			})
		})
	}
}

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
