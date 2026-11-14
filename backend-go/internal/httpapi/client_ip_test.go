package httpapi

import (
	"net/http/httptest"
	"net/netip"
	"testing"
)

func TestClientAddressTrustBoundary(t *testing.T) {
	loopback := []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32"), netip.MustParsePrefix("::1/128")}
	for _, tc := range []struct {
		name, peer string
		headers    []string
		trusted    []netip.Prefix
		want       string
	}{
		{"no implicit trust", "127.0.0.1:50000", []string{"198.51.100.1"}, nil, "127.0.0.1"},
		{"direct spoof", "203.0.113.1:50000", []string{"198.51.100.1"}, loopback, "203.0.113.1"},
		{"trusted ipv4", "127.0.0.1:50000", []string{"198.51.100.1"}, loopback, "198.51.100.1"},
		{"trusted ipv6", "[::1]:50000", []string{"2001:db8::123"}, loopback, "2001:db8::123"},
		{"mapped addresses share quota", "[::ffff:127.0.0.1]:50000", []string{"::ffff:198.51.100.1"}, loopback, "198.51.100.1"},
		{"missing header", "127.0.0.1:50000", nil, loopback, "127.0.0.1"},
		{"invalid header", "127.0.0.1:50000", []string{"client.invalid"}, loopback, "127.0.0.1"},
		{"chain rejected", "127.0.0.1:50000", []string{"198.51.100.1, 203.0.113.1"}, loopback, "127.0.0.1"},
		{"duplicate rejected", "127.0.0.1:50000", []string{"198.51.100.1", "203.0.113.1"}, loopback, "127.0.0.1"},
		{"zone rejected", "127.0.0.1:50000", []string{"fe80::1%eth0"}, loopback, "127.0.0.1"},
		{"unspecified rejected", "127.0.0.1:50000", []string{"0.0.0.0"}, loopback, "127.0.0.1"},
		{"multicast rejected", "127.0.0.1:50000", []string{"ff02::1"}, loopback, "127.0.0.1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest("GET", "/", nil)
			r.RemoteAddr = tc.peer
			for _, value := range tc.headers {
				r.Header.Add("X-Real-IP", value)
			}
			r.Header.Set("X-Forwarded-For", "192.0.2.123")
			if got := clientIP(r, tc.trusted); got != tc.want {
				t.Fatalf("client IP = %q, want %q", got, tc.want)
			}
		})
	}
}
