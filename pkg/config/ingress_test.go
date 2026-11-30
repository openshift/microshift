package config

import (
	"testing"

	"github.com/stretchr/testify/require"
)

// OCP-84260: Negative Logging Config Validation.
func TestIngressAccessLoggingInvalidConfiguration(t *testing.T) {
	for _, tc := range []struct {
		name   string
		dropin string
		err    string
	}{
		{
			name: "negative cookie maxLength",
			dropin: `
ingress:
  accessLogging:
    httpCaptureCookies:
    - matchType: Exact
      maxLength: -1
      name: foo
    status: Enabled
`,
			err: "invalid cookie maxLength: -1. Must be between 1 and 1024",
		},
		{
			name: "zero cookie maxLength",
			dropin: `
ingress:
  accessLogging:
    httpCaptureCookies:
    - matchType: Exact
      maxLength: 0
      name: foo
    status: Enabled
`,
			err: "invalid cookie maxLength: 0. Must be between 1 and 1024",
		},
		{
			name: "invalid cookie name",
			dropin: `
ingress:
  accessLogging:
    httpCaptureCookies:
    - matchType: Exact
      maxLength: 100
      name: "foo 33#?-"
    status: Enabled
`,
			err: "cookie name 'foo 33#?-' contains invalid characters",
		},
		{
			name: "negative request header maxLength",
			dropin: `
ingress:
  accessLogging:
    httpCaptureHeaders:
      request:
      - maxLength: -1
        name: Host
      response:
      - maxLength: 10
        name: Server
    status: Enabled
`,
			err: "invalid request header: header 'Host' maxLength must be at least 1",
		},
		{
			name: "invalid status",
			dropin: `
ingress:
  accessLogging:
    httpCaptureHeaders:
      request:
      - maxLength: 10
        name: Host
    status: Enable
`,
			err: "invalid access logging status: Enable",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := getActiveConfigFromYAMLDropins([][]byte{[]byte(tc.dropin)})
			require.ErrorContains(t, err, tc.err)
			require.Nil(t, cfg)
		})
	}
}

// OCP-84260: Negative Logging Config Validation.
func TestIngressAccessLoggingCookiesWithoutStatus(t *testing.T) {
	cfg, err := getActiveConfigFromYAMLDropins([][]byte{[]byte(`
ingress:
  accessLogging:
    httpCaptureCookies:
    - matchType: Prefix
      maxLength: 100
      namePrefix: foo
`)})
	require.NoError(t, err)
	require.Equal(t, AccessLoggingDisabled, cfg.Ingress.AccessLogging.Status)
	require.Len(t, cfg.Ingress.AccessLogging.HttpCaptureCookies, 1)
	cookie := cfg.Ingress.AccessLogging.HttpCaptureCookies[0]
	require.EqualValues(t, "Prefix", cookie.MatchType)
	require.EqualValues(t, 100, cookie.MaxLength)
	require.Equal(t, "foo", cookie.NamePrefix)
}
