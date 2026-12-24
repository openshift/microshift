package c2cc

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"

	"github.com/stretchr/testify/require"
)

func TestRetryOVNCleanup(t *testing.T) {
	unavailable := errors.New("OVN northbound socket refused the connection")

	t.Run("OVN becomes reachable after failed and stalled attempts", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			attempts := 0
			ctx, cancel := context.WithTimeout(t.Context(), 3*connectTimeout)
			defer cancel()
			err := retryOVNCleanup(ctx, true, func(attempt context.Context) error {
				attempts++
				switch attempts {
				case 1:
					return unavailable
				case 2:
					<-attempt.Done()
					return attempt.Err()
				default:
					return nil
				}
			})
			require.NoError(t, err)
			require.Equal(t, 3, attempts)
		})
	})

	t.Run("shutdown interrupts a blocked cleanup", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			started := make(chan struct{})
			result := make(chan error, 1)
			go func() {
				result <- retryOVNCleanup(ctx, true, func(attempt context.Context) error {
					close(started)
					<-attempt.Done()
					return attempt.Err()
				})
			}()
			<-started
			cancel()
			synctest.Wait()
			select {
			case err := <-result:
				require.ErrorIs(t, err, context.Canceled)
			default:
				t.Fatal("shutdown did not interrupt OVN cleanup")
			}
		})
	})

	t.Run("unmanaged networking makes one attempt", func(t *testing.T) {
		attempts := 0
		err := retryOVNCleanup(t.Context(), false, func(context.Context) error {
			attempts++
			return unavailable
		})
		require.ErrorIs(t, err, unavailable)
		require.Equal(t, 1, attempts)
	})
}
