package components

import (
	"github.com/openshift/microshift/pkg/assets"
	"github.com/openshift/microshift/pkg/config"
)

func generateDNSParams(cfg *config.Config) assets.RenderParams {
	params := assets.RenderParams{
		"ClusterIP":     cfg.Network.DNS,
		"HostsEnabled":  cfg.DNS.Hosts.Status == config.HostsStatusEnabled,
		"DNSRequests":   cfg.DNS.Resources.Requests,
		"DNSLimits":     cfg.DNS.Resources.Limits,
		"C2CCDNSBlocks": "",
	}
	if cfg.C2CC.IsEnabled() {
		params["C2CCDNSBlocks"] = config.RenderC2CCDNSBlocks(cfg.C2CC.Resolved, *cfg.C2CC.DNS.CacheTTL, *cfg.C2CC.DNS.CacheNegativeTTL)
	}
	return params
}
