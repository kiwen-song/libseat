package config

import (
	"crypto/hmac"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

type Config struct {
	Environment, Addr, DatabasePath, Timezone, LogLevel      string
	KeyID                                                    string
	Keys                                                     map[string][]byte
	FingerprintKey                                           []byte
	OpsToken                                                 string
	AccessTTL, RefreshTTL                                    time.Duration
	ProviderURL, ProviderHMAC, ProviderAESKey, ProviderAESIV string
	ProviderTimeout, ProviderInterval, AccountInterval       time.Duration
	OCRURL, OCRToken                                         string
	OCRTimeout                                               time.Duration
	OCRRequiredForReady                                      bool
	WorkerConcurrency                                        int
	ScanInterval, LeaseTTL, ReconcileInterval, MaxTaskWindow time.Duration
	EventRetention, IdempotencyRetention                     time.Duration
	AllowedOrigins                                           []string
	TrustedProxies                                           []netip.Prefix
	MaxBodyBytes                                             int64
}

func Load() (Config, error) {
	c := Config{
		Environment: env("APP_ENV", "development"), Addr: env("HTTP_ADDR", "127.0.0.1:7790"),
		DatabasePath: env("DATABASE_PATH", "var/libseat.db"), Timezone: env("TZ", "Asia/Shanghai"), LogLevel: env("LOG_LEVEL", "info"),
		KeyID: env("MASTER_KEY_ID", "v1"), Keys: map[string][]byte{}, OpsToken: os.Getenv("OPS_TOKEN"),
		ProviderURL: env("LNU_BASE_URL", "http://libseat.lnu.edu.cn"), ProviderHMAC: env("LNU_HMAC_SECRET", "leos3cr3t"),
		ProviderAESKey: env("LNU_AES_KEY", "server_date_time"), ProviderAESIV: env("LNU_AES_IV", "client_date_time"),
		OCRURL: os.Getenv("OCR_URL"), OCRToken: os.Getenv("OCR_INTERNAL_TOKEN"),
		MaxBodyBytes: 1 << 20,
	}
	var err error
	if c.Keys[c.KeyID], err = key(os.Getenv("MASTER_KEY")); err != nil {
		return c, fmt.Errorf("MASTER_KEY must be a base64-encoded 32-byte key")
	}
	if c.FingerprintKey, err = key(os.Getenv("IDEMPOTENCY_HMAC_KEY")); err != nil {
		return c, fmt.Errorf("IDEMPOTENCY_HMAC_KEY must be a separate base64-encoded 32-byte key")
	}
	if hmac.Equal(c.FingerprintKey, c.Keys[c.KeyID]) {
		return c, fmt.Errorf("IDEMPOTENCY_HMAC_KEY must differ from MASTER_KEY")
	}
	if extra := os.Getenv("MASTER_PREVIOUS_KEYS"); extra != "" {
		var values map[string]string
		if json.Unmarshal([]byte(extra), &values) != nil {
			return c, fmt.Errorf("MASTER_PREVIOUS_KEYS must be a JSON object")
		}
		for id, text := range values {
			if id == "" || id == c.KeyID {
				return c, fmt.Errorf("previous key IDs must be unique")
			}
			k, e := key(text)
			if e != nil {
				return c, fmt.Errorf("invalid previous master key")
			}
			c.Keys[id] = k
		}
	}
	if len(c.OpsToken) < 32 {
		return c, fmt.Errorf("OPS_TOKEN must contain at least 32 characters")
	}
	if len(c.ProviderAESKey) != 16 || len(c.ProviderAESIV) != 16 {
		return c, fmt.Errorf("LNU AES key and IV must each contain 16 bytes")
	}
	if c.Environment != "development" && c.Environment != "production" {
		return c, fmt.Errorf("APP_ENV must be development or production")
	}
	if c.LogLevel != "debug" && c.LogLevel != "info" && c.LogLevel != "warn" && c.LogLevel != "error" {
		return c, fmt.Errorf("LOG_LEVEL must be debug, info, warn or error")
	}
	if _, err = time.LoadLocation(c.Timezone); err != nil {
		return c, fmt.Errorf("invalid TZ")
	}
	if _, _, err = net.SplitHostPort(c.Addr); err != nil {
		return c, fmt.Errorf("invalid HTTP_ADDR")
	}
	for _, value := range strings.Split(os.Getenv("TRUSTED_PROXY_CIDRS"), ",") {
		value = strings.TrimSpace(value)
		if value == "" {
			continue
		}
		prefix, e := netip.ParsePrefix(value)
		if e != nil {
			return c, fmt.Errorf("invalid TRUSTED_PROXY_CIDRS")
		}
		c.TrustedProxies = append(c.TrustedProxies, prefix.Masked())
	}
	if err = trustedURL(c.ProviderURL); err != nil {
		return c, fmt.Errorf("invalid LNU_BASE_URL")
	}
	if c.OCRURL != "" {
		if trustedURL(c.OCRURL) != nil || len(c.OCRToken) < 32 {
			return c, fmt.Errorf("OCR_URL requires a trusted HTTP URL and OCR_INTERNAL_TOKEN of at least 32 characters")
		}
	}
	for _, d := range []struct {
		name, def string
		target    *time.Duration
	}{
		{"APP_ACCESS_TTL", "15m", &c.AccessTTL}, {"APP_REFRESH_TTL", "720h", &c.RefreshTTL},
		{"LNU_TIMEOUT", "20s", &c.ProviderTimeout}, {"LNU_GLOBAL_INTERVAL", "250ms", &c.ProviderInterval}, {"LNU_ACCOUNT_INTERVAL", "250ms", &c.AccountInterval},
		{"OCR_TIMEOUT", "10s", &c.OCRTimeout}, {"TASK_SCAN_INTERVAL", "1s", &c.ScanInterval}, {"TASK_LEASE_TTL", "60s", &c.LeaseTTL},
		{"RECONCILE_INTERVAL", "5s", &c.ReconcileInterval}, {"TASK_MAX_WINDOW", "10m", &c.MaxTaskWindow},
		{"EVENT_RETENTION", "720h", &c.EventRetention}, {"IDEMPOTENCY_RETENTION", "720h", &c.IdempotencyRetention},
	} {
		*d.target, err = time.ParseDuration(env(d.name, d.def))
		if err != nil || *d.target <= 0 {
			return c, fmt.Errorf("invalid %s", d.name)
		}
	}
	if c.AccessTTL > 24*time.Hour || c.RefreshTTL < c.AccessTTL || c.RefreshTTL > 365*24*time.Hour {
		return c, fmt.Errorf("invalid App token lifetimes")
	}
	if c.LeaseTTL < 3*c.ProviderTimeout || c.LeaseTTL < 3*c.OCRTimeout {
		return c, fmt.Errorf("TASK_LEASE_TTL must cover at least three provider/OCR timeouts")
	}
	if c.ProviderInterval < 50*time.Millisecond || c.AccountInterval < 50*time.Millisecond {
		return c, fmt.Errorf("provider intervals must be at least 50ms")
	}
	if c.MaxTaskWindow > time.Hour || c.IdempotencyRetention < 24*time.Hour {
		return c, fmt.Errorf("task window/retention exceeds permitted range")
	}
	c.WorkerConcurrency, err = strconv.Atoi(env("WORKER_CONCURRENCY", "2"))
	if err != nil || c.WorkerConcurrency < 1 || c.WorkerConcurrency > 8 {
		return c, fmt.Errorf("WORKER_CONCURRENCY must be 1–8")
	}
	c.OCRRequiredForReady, err = strconv.ParseBool(env("OCR_REQUIRED_FOR_READY", "false"))
	if err != nil {
		return c, fmt.Errorf("invalid OCR_REQUIRED_FOR_READY")
	}
	if c.OCRRequiredForReady && c.OCRURL == "" {
		return c, fmt.Errorf("OCR_REQUIRED_FOR_READY requires OCR_URL")
	}
	for _, origin := range strings.Split(os.Getenv("CORS_ORIGINS"), ",") {
		origin = strings.TrimSpace(origin)
		if origin == "" {
			continue
		}
		if trustedURL(origin) != nil || strings.Contains(origin, "*") {
			return c, fmt.Errorf("invalid CORS_ORIGINS")
		}
		c.AllowedOrigins = append(c.AllowedOrigins, origin)
	}
	return c, nil
}

func env(name, fallback string) string {
	if s := os.Getenv(name); s != "" {
		return s
	}
	return fallback
}
func key(s string) ([]byte, error) {
	b, e := base64.StdEncoding.DecodeString(s)
	if e != nil || len(b) != 32 {
		return nil, fmt.Errorf("invalid key")
	}
	return b, nil
}
func trustedURL(s string) error {
	u, e := url.Parse(s)
	if e != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return fmt.Errorf("invalid trusted URL")
	}
	return nil
}
