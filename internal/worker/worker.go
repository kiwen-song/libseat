package worker

import (
	"context"
	"sync"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/service"
)

type Worker struct{ Service *service.Service }
type job struct{ kind, id string }

func (w *Worker) Run(ctx context.Context) {
	s := w.Service
	executionCtx, stopExecutions := context.WithCancel(context.Background())
	defer stopExecutions()
	jobs := make(chan job, s.Config.WorkerConcurrency)
	var runningMu sync.Mutex
	running := map[job]bool{}
	var workers sync.WaitGroup
	for i := 0; i < s.Config.WorkerConcurrency; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			for j := range jobs {
				if ctx.Err() != nil {
					return
				}
				e := s.Execute(executionCtx, j.kind, j.id, auth.ID("wrk_"))
				if e != nil {
					code := domain.SafeError(e).Code
					if code != "ACCOUNT_BUSY" && code != "TASK_STATE_CONFLICT" && code != "LEASE_LOST" && s.Log != nil {
						s.Log.Warn("worker operation deferred", "resource_kind", j.kind, "error_code", code)
					}
				}
				runningMu.Lock()
				delete(running, j)
				runningMu.Unlock()
				s.Signal()
			}
		}()
	}
	s.WorkerReady.Store(true)
	nextMaintenance := time.Time{}
	loop := func() {
		for ctx.Err() == nil {
			if e := s.MaterializeSchedules(ctx); e != nil && s.Log != nil {
				s.Log.Warn("schedule scan deferred", "error_code", domain.SafeError(e).Code)
			}
			for _, kind := range []string{"tasks", "booking_attempts", "reservation_operations"} {
				ids, e := s.DB.Due(ctx, kind, s.Now(), 100)
				if e != nil {
					if s.Log != nil {
						s.Log.Warn("queue scan deferred", "error_code", domain.SafeError(e).Code)
					}
					continue
				}
				for _, id := range ids {
					j := job{kind, id}
					runningMu.Lock()
					if running[j] {
						runningMu.Unlock()
						continue
					}
					select {
					case jobs <- j:
						running[j] = true
					default:
					}
					runningMu.Unlock()
				}
			}
			if _, e := s.DB.DeliverOutbox(ctx, s.Now(), 100); e != nil && s.Log != nil {
				s.Log.Warn("notification delivery deferred", "error_code", domain.SafeError(e).Code)
			}
			if !s.Now().Before(nextMaintenance) {
				if e := s.Maintain(ctx); e != nil && s.Log != nil {
					s.Log.Warn("maintenance deferred", "error_code", domain.SafeError(e).Code)
				}
				nextMaintenance = s.Now().Add(10 * time.Second)
			}
			now := s.Now()
			at := s.DB.NextWake(ctx, now)
			wait := min(s.Config.ScanInterval, max(10*time.Millisecond, at.Sub(now)))
			timer := time.NewTimer(wait)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-s.Wake:
				timer.Stop()
			case <-timer.C:
			}
		}
	}
	loop()
	s.WorkerReady.Store(false)
	close(jobs)
	done := make(chan struct{})
	go func() { workers.Wait(); close(done) }()
	grace := time.NewTimer(30 * time.Second)
	defer grace.Stop()
	select {
	case <-done:
		return
	case <-grace.C:
		stopExecutions()
		<-done
	}
}
