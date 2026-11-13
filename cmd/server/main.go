package main

import (
	"context"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/captcha"
	"libseat/backend/internal/config"
	"libseat/backend/internal/httpapi"
	"libseat/backend/internal/observability"
	"libseat/backend/internal/provider/lnu"
	"libseat/backend/internal/repository/sqlite"
	"libseat/backend/internal/service"
	"libseat/backend/internal/worker"
)

type safeHTTPLog struct{}

func (safeHTTPLog) Write(p []byte) (int, error) {
	fmt.Fprintln(os.Stderr, "HTTP transport warning")
	return len(p), nil
}
func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		healthcheck()
		return
	}
	if e := run(); e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
}
func run() error {
	cfg, e := config.Load()
	if e != nil {
		return e
	}
	logger := observability.Logger(os.Stdout, cfg.LogLevel)
	metrics := observability.New()
	db, e := sqlite.Open(cfg.DatabasePath)
	if e != nil {
		return fmt.Errorf("cannot open database")
	}
	defer db.Close()
	if e = db.Migrate(context.Background()); e != nil {
		return fmt.Errorf("database migration failed: %w", e)
	}
	cipher, e := auth.NewCipher(cfg.KeyID, cfg.Keys)
	if e != nil {
		return e
	}
	provider, e := lnu.New(lnu.Options{BaseURL: cfg.ProviderURL, HMACSecret: cfg.ProviderHMAC, AESKey: cfg.ProviderAESKey, AESIV: cfg.ProviderAESIV, Timeout: cfg.ProviderTimeout, GlobalInterval: cfg.ProviderInterval, AccountInterval: cfg.AccountInterval, Observe: func(effect lnu.Effect, d time.Duration, kind string) {
		metrics.Observe("provider_"+string(effect)+"_duration", d)
		if kind != "ok" {
			metrics.Add("provider_errors_total", 1)
		}
	}})
	if e != nil {
		return e
	}
	solver := captcha.New(cfg.OCRURL, cfg.OCRToken, cfg.OCRTimeout)
	solver.Observe = func(kind string, elapsed time.Duration, status string) {
		metrics.Observe("ocr_"+kind+"_duration", elapsed)
		metrics.Add("ocr_"+kind+"_"+status+"_total", 1)
	}
	s := service.New(db, provider, solver, cipher, cfg, logger)
	s.Metrics = metrics
	if e = s.Maintain(context.Background()); e != nil {
		return fmt.Errorf("restart maintenance failed")
	}
	stopCtx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	workerDone := make(chan struct{})
	go func() { defer close(workerDone); (&worker.Worker{Service: s}).Run(stopCtx) }()
	srv := &http.Server{Addr: cfg.Addr, Handler: httpapi.New(s, metrics), ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, WriteTimeout: 0, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 << 10, ErrorLog: log.New(safeHTTPLog{}, "", 0)}
	serverErrors := make(chan error, 1)
	go func() { serverErrors <- srv.ListenAndServe() }()
	logger.Info("Go API started", "listen_address", cfg.Addr, "api_version", "v1", "ocr_configured", solver.Available())
	select {
	case <-stopCtx.Done():
	case e := <-serverErrors:
		stop()
		if e != nil && e != http.ErrServerClosed {
			srv.Close()
			<-workerDone
			return fmt.Errorf("HTTP listener failed")
		}
	}
	shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if e = srv.Shutdown(shutdown); e != nil {
		srv.Close()
	}
	<-workerDone
	logger.Info("Go API stopped")
	return nil
}
func healthcheck() {
	addr := os.Getenv("HTTP_ADDR")
	if addr == "" {
		addr = "127.0.0.1:7790"
	}
	host, port, e := net.SplitHostPort(addr)
	if e != nil {
		os.Exit(1)
	}
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	client := http.Client{Timeout: 2 * time.Second}
	r, e := client.Get("http://" + net.JoinHostPort(host, port) + "/health/live")
	if e != nil {
		os.Exit(1)
	}
	defer r.Body.Close()
	if r.StatusCode != 200 {
		os.Exit(1)
	}
}
