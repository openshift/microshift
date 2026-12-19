package config

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func Test_FeatureGates_SpecialHandlingConfig(t *testing.T) {
	cfg, err := getActiveConfigFromYAMLDropins([][]byte{[]byte(`
apiServer:
  featureGates:
    featureSet: CustomNoUpgrade
    customNoUpgrade:
      enabled: [CustomEnabled]
      disabled: [CustomDisabled]
    specialHandlingSupportExceptionRequired:
      enabled: [ExemptEnabled]
      disabled: [ExemptDisabled]
`)})
	require.NoError(t, err)
	assert.Equal(t, FeatureGates{
		FeatureSet: FeatureSetCustomNoUpgrade,
		CustomNoUpgrade: EnableDisableFeatures{
			Enabled:  []string{"CustomEnabled"},
			Disabled: []string{"CustomDisabled"},
		},
		SpecialHandlingSupportExceptionRequired: EnableDisableFeatures{
			Enabled:  []string{"ExemptEnabled"},
			Disabled: []string{"ExemptDisabled"},
		},
	}, cfg.ApiServer.FeatureGates)

	args, err := cfg.ApiServer.FeatureGates.ToApiserverArgs()
	require.NoError(t, err)
	assert.Equal(t, []string{
		"CustomDisabled=false",
		"CustomEnabled=true",
		"ExemptDisabled=false",
		"ExemptEnabled=true",
	}, args)
}
