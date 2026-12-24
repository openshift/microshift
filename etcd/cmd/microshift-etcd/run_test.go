package main

import (
	"testing"
	"time"

	"github.com/openshift/microshift/pkg/config"
)

func TestEtcdUsesRuntimeSettings(t *testing.T) {
	s := NewEtcd(&config.EtcdRuntimeConfig{
		NodeName:                "edge-node",
		NodeIP:                  "192.0.2.42",
		TLS:                     config.TLSConfig{MinVersion: "VersionTLS12", CipherSuites: []string{"TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"}},
		QuotaBackendBytes:       536870912,
		MinDefragBytes:          104857600,
		MaxFragmentedPercentage: 35,
		DefragCheckFreq:         time.Minute,
	})
	if s.etcdCfg.Name != "edge-node" || s.etcdCfg.AdvertiseClientUrls[0].String() != "https://192.0.2.42:2379" {
		t.Fatalf("unexpected etcd identity: name=%q, advertise=%v", s.etcdCfg.Name, s.etcdCfg.AdvertiseClientUrls)
	}
	if s.etcdCfg.TlsMinVersion != "TLS1.2" || len(s.etcdCfg.CipherSuites) != 1 || s.etcdCfg.CipherSuites[0] != "TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256" {
		t.Fatalf("unexpected etcd TLS settings: tls=%q, cipherSuites=%v", s.etcdCfg.TlsMinVersion, s.etcdCfg.CipherSuites)
	}
	if s.etcdCfg.QuotaBackendBytes != 536870912 || s.minDefragBytes != 104857600 || s.maxFragmentedPercentage != 35 || s.defragCheckFreq != time.Minute {
		t.Fatalf("unexpected etcd storage settings: quota=%d, min=%d, max=%v, interval=%v", s.etcdCfg.QuotaBackendBytes, s.minDefragBytes, s.maxFragmentedPercentage, s.defragCheckFreq)
	}
}
