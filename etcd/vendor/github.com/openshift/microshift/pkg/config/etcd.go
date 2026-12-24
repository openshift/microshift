package config

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"time"
)

const (
	// Etcd performance degrades significantly if the memory available
	// is less than 128MB, enforce this minimum.
	EtcdMinimumMemoryLimit = 128
)

type EtcdConfig struct {
	// Set a memory limit on the etcd process; etcd will begin paging
	// memory when it gets to this value. 0 means no limit.
	MemoryLimitMB uint64 `json:"memoryLimitMB"`

	// The limit on the size of the etcd database; etcd will start
	// failing writes if its size on disk reaches this value
	QuotaBackendBytes int64 `json:"-"`

	// If the backend is fragmented more than
	// `maxFragmentedPercentage` and the database size is greater than
	// `minDefragBytes`, do a defrag.
	MinDefragBytes          int64   `json:"-"`
	MaxFragmentedPercentage float64 `json:"-"`

	// How often to check the conditions for defragging (0 means no
	// defrags, except for a single on startup).
	DefragCheckFreq time.Duration `json:"-"`
}

func defaultEtcdConfig() EtcdConfig {
	return EtcdConfig{
		QuotaBackendBytes:       8 * 1024 * 1024 * 1024,
		MinDefragBytes:          100 * 1024 * 1024,
		MaxFragmentedPercentage: 45,
		DefragCheckFreq:         5 * time.Minute,
	}
}

// EtcdRuntimeConfig contains only the settings used by microshift-etcd.
// The MicroShift parent configures the systemd scope's memory limit separately.
type EtcdRuntimeConfig struct {
	NodeName                string
	NodeIP                  string
	TLS                     TLSConfig
	QuotaBackendBytes       int64
	MinDefragBytes          int64
	MaxFragmentedPercentage float64
	DefragCheckFreq         time.Duration
}

// ActiveConfigForEtcd reads the same files and drop-ins as ActiveConfig but
// does not compute or validate settings that the etcd process does not consume.
func ActiveConfigForEtcd() (*EtcdRuntimeConfig, error) {
	files, err := readConfigFiles(ConfigFile, ConfigDropInDir)
	if err != nil {
		return nil, err
	}
	return loadForEtcd(files)
}

func loadForEtcd(files [][]byte) (*EtcdRuntimeConfig, error) {
	patch, err := mergeConfigDropins(files)
	if err != nil {
		return nil, err
	}
	var input struct {
		Node struct {
			HostnameOverride string `json:"hostnameOverride"`
			NodeIP           string `json:"nodeIP"`
		} `json:"node"`
		APIServer struct {
			TLS TLSConfig `json:"tls"`
		} `json:"apiServer"`
	}
	if len(patch) != 0 {
		if err := json.Unmarshal(patch, &input); err != nil {
			return nil, fmt.Errorf("failed to unmarshal etcd settings: %w", err)
		}
	}

	node := Node{HostnameOverride: input.Node.HostnameOverride, NodeIP: input.Node.NodeIP}
	if err := node.setIdentityDefaults(); err != nil {
		return nil, err
	}
	if err := validateNodeIP(node.NodeIP); err != nil {
		return nil, fmt.Errorf("invalid configuration: %w", err)
	}

	tls := input.APIServer.TLS
	tls.UpdateValues()
	if err := tls.Validate(); err != nil {
		return nil, fmt.Errorf("invalid configuration: error validating apiServer.tls: %w", err)
	}

	defaults := defaultEtcdConfig()
	return &EtcdRuntimeConfig{
		NodeName:                node.HostnameOverride,
		NodeIP:                  node.NodeIP,
		TLS:                     tls,
		QuotaBackendBytes:       defaults.QuotaBackendBytes,
		MinDefragBytes:          defaults.MinDefragBytes,
		MaxFragmentedPercentage: defaults.MaxFragmentedPercentage,
		DefragCheckFreq:         defaults.DefragCheckFreq,
	}, nil
}

func (cfg *Config) EtcdConfigPath() string {
	return filepath.Join(DataDir, "etcd", "config")
}
