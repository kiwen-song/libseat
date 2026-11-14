package httpapi

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func (a *API) events(w http.ResponseWriter, r *http.Request, p domain.Principal) {
	s := a.Service
	last := r.Header.Get("Last-Event-ID")
	var sequence int64
	reset := false
	if last != "" {
		if !domain.ValidID(last) {
			a.failure(w, r, domain.Invalid("Last-Event-ID 无效"))
			return
		}
		seq, retained, e := s.DB.EventPosition(r.Context(), p.UserID, last)
		if e != nil {
			a.failure(w, r, e)
			return
		}
		sequence = seq
		reset = !retained
	} else {
		seq, e := s.DB.LatestEvent(r.Context(), p.UserID)
		if e != nil {
			a.failure(w, r, e)
			return
		}
		sequence = seq
	}
	if _, ok := w.(http.Flusher); !ok {
		a.failure(w, r, domain.Err(500, "STREAM_UNAVAILABLE", "当前响应不支持事件流"))
		return
	}
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache, no-transform")
	w.Header().Set("X-Accel-Buffering", "no")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(200)
	controller := http.NewResponseController(w)
	write := func(text string) bool {
		_ = controller.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if _, e := fmt.Fprint(w, text); e != nil {
			return false
		}
		if e := controller.Flush(); e != nil {
			return false
		}
		return true
	}
	if !write(": connected\n\n") {
		return
	}
	if reset {
		write("event: events.reset_required\ndata: {\"reason\":\"retention_expired\"}\n\n")
		return
	}
	poll := time.NewTicker(time.Second)
	defer poll.Stop()
	heartbeat := time.NewTicker(15 * time.Second)
	defer heartbeat.Stop()
	valid := func() bool {
		if !s.DB.SessionActive(r.Context(), p, s.Now()) {
			return false
		}
		if bearer := r.Header.Get("Authorization"); bearer != "" {
			_, e := s.DB.AuthAccess(r.Context(), strings.TrimPrefix(bearer, "Bearer "), s.Now())
			return e == nil
		}
		return true
	}
	for {
		if !valid() {
			return
		}
		events, e := s.DB.Events(r.Context(), p.UserID, sqlite.EventQuery{After: sequence, Forward: true, Limit: 100})
		if e != nil {
			return
		}
		for _, event := range events {
			if !valid() {
				return
			}
			data, e := json.Marshal(event)
			if e != nil {
				return
			}
			if !write(fmt.Sprintf("id: %s\nevent: %s\ndata: %s\n\n", event.EventID, event.Type, data)) {
				return
			}
			sequence = event.Sequence
		}
		select {
		case <-r.Context().Done():
			return
		case <-poll.C:
		case <-heartbeat.C:
			if !write(": heartbeat\n\n") {
				return
			}
		}
	}
}
func (a *API) metrics(w http.ResponseWriter, r *http.Request) {
	counts, e := a.Service.DB.Counts(r.Context())
	if e != nil {
		a.failure(w, r, e)
		return
	}
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	a.Metrics.Write(w)
	for _, key := range sqlite.SortedKeys(counts) {
		fmt.Fprintf(w, "libseat_queue_%s %d\n", key, counts[key])
	}
	fmt.Fprintf(w, "libseat_worker_ready %d\n", boolInt(a.Service.WorkerReady.Load()))
}
func boolInt(v bool) int {
	if v {
		return 1
	}
	return 0
}
