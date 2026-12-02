package controllers

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func TestWaitForSystemNamespaces(t *testing.T) {
	for _, tc := range []struct{ existing, missing string }{
		{metav1.NamespacePublic, metav1.NamespaceSystem},
		{metav1.NamespaceSystem, metav1.NamespacePublic},
	} {
		t.Run(tc.missing+" is created late", func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				namespaces := fake.NewSimpleClientset(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: tc.existing}}).CoreV1().Namespaces()
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				result := make(chan error, 1)
				go func() { result <- waitForSystemNamespaces(ctx, namespaces) }()

				synctest.Wait()
				select {
				case err := <-result:
					t.Fatalf("readiness returned before %s existed: %v", tc.missing, err)
				default:
				}

				_, err := namespaces.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: tc.missing}}, metav1.CreateOptions{})
				require.NoError(t, err)
				require.NoError(t, <-result)
			})
		})
	}

	t.Run("missing namespace respects startup deadline", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			namespaces := fake.NewSimpleClientset(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: metav1.NamespaceSystem}}).CoreV1().Namespaces()
			err := waitForSystemNamespaces(ctx, namespaces)
			require.ErrorIs(t, err, context.DeadlineExceeded)
			require.ErrorContains(t, err, metav1.NamespacePublic)
		})
	})
}
