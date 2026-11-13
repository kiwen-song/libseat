package httpapi

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
)

// Nginx must overwrite X-Real-IP with its verified client address. Forwarded
// headers from every other peer, including X-Forwarded-For chains, are ignored.
func clientIP(r *http.Request, trusted []netip.Prefix) string {
	host := r.RemoteAddr
	if value, _, err := net.SplitHostPort(host); err == nil {
		host = value
	}
	peer, err := netip.ParseAddr(host)
	if err != nil || peer.Zone() != "" {
		return host
	}
	peer = peer.Unmap()
	for _, prefix := range trusted {
		if !prefix.Contains(peer) {
			continue
		}
		values := r.Header.Values("X-Real-IP")
		if len(values) == 1 {
			address, e := netip.ParseAddr(strings.TrimSpace(values[0]))
			if e == nil && address.Zone() == "" && !address.IsUnspecified() && !address.IsMulticast() {
				return address.Unmap().String()
			}
		}
		break
	}
	return peer.String()
}
