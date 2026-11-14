package config

import (
	"bytes"
	"encoding/base64"
	"testing"
)

func TestTrustedProxyConfiguration(t *testing.T) {
	t.Setenv("MASTER_KEY", base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{1}, 32)))
	t.Setenv("IDEMPOTENCY_HMAC_KEY", base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{2}, 32)))
	t.Setenv("OPS_TOKEN", "synthetic-ops-token-32-bytes-long")
	for _, tc := range []struct {
		value string
		count int
		valid bool
	}{
		{"", 0, true},
		{"127.0.0.1/32, ::1/128", 2, true},
		{"192.0.2.7/24", 1, true},
		{"127.0.0.1", 0, false},
		{"proxy.example.com/32", 0, false},
		{"127.0.0.1/33", 0, false},
	} {
		t.Run(tc.value, func(t *testing.T) {
			t.Setenv("TRUSTED_PROXY_CIDRS", tc.value)
			cfg, err := Load()
			if (err == nil) != tc.valid {
				t.Fatalf("configuration validity = %v, want %v: %v", err == nil, tc.valid, err)
			}
			if tc.valid && len(cfg.TrustedProxies) != tc.count {
				t.Fatalf("trusted proxies = %d, want %d", len(cfg.TrustedProxies), tc.count)
			}
		})
	}
}
