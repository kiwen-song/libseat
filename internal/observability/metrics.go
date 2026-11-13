package observability

import (
	"fmt"
	"io"
	"log/slog"
	"sort"
	"strings"
	"sync"
	"time"
)

type Metrics struct {
	mu       sync.Mutex
	counters map[string]int64
	sums     map[string]float64
}

func New() *Metrics                         { return &Metrics{counters: map[string]int64{}, sums: map[string]float64{}} }
func (m *Metrics) Add(name string, n int64) { m.mu.Lock(); m.counters[name] += n; m.mu.Unlock() }
func (m *Metrics) Observe(name string, d time.Duration) {
	m.mu.Lock()
	m.counters[name+"_count"]++
	m.sums[name+"_seconds_sum"] += d.Seconds()
	m.mu.Unlock()
}
func (m *Metrics) Write(w io.Writer) {
	m.mu.Lock()
	defer m.mu.Unlock()
	keys := []string{}
	for k := range m.counters {
		keys = append(keys, k)
	}
	for k := range m.sums {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if v, ok := m.counters[k]; ok {
			fmt.Fprintf(w, "libseat_%s %d\n", k, v)
		} else {
			fmt.Fprintf(w, "libseat_%s %.6f\n", k, m.sums[k])
		}
	}
}

func Logger(w io.Writer, level string) *slog.Logger {
	var l slog.Level
	_ = l.UnmarshalText([]byte(level))
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{Level: l, ReplaceAttr: func(_ []string, a slog.Attr) slog.Attr {
		key := strings.ToLower(a.Key)
		for _, bad := range []string{"password", "token", "secret", "signature", "authorization", "image", "body", "query", "url"} {
			if strings.Contains(key, bad) {
				return slog.String(a.Key, "[REDACTED]")
			}
		}
		if a.Key == slog.TimeKey {
			a.Value = slog.TimeValue(a.Value.Time().UTC())
		}
		return a
	}}))
}
