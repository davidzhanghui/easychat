package main

import (
	"context"
	"crypto/tls"
	"errors"
	"log"
	"net/http"
	"os/signal"
	"syscall"
	"time"

	"easychat/server/internal/auth"
	"easychat/server/internal/config"
	"easychat/server/internal/httpapi"
	"easychat/server/internal/media"
	"easychat/server/internal/relay"
	"easychat/server/internal/storage"
)

func main() {
	cfg, err := config.LoadFromEnv()
	if err != nil {
		log.Fatalf("config error: %v", err)
	}

	store, err := storage.OpenSQLite(cfg.SQLitePath)
	if err != nil {
		log.Fatalf("sqlite init error: %v", err)
	}
	defer func() { _ = store.Close() }()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	var mediaStore media.Store
	if cfg.DevMockR2 {
		log.Printf("WARN: running with EASYCHAT_DEV_MOCK_R2=1 (mock R2 store)")
		mediaStore = media.NewMockStore(cfg.R2Bucket)
	} else {
		r2, err := media.NewR2Store(ctx, cfg.R2AccountID, cfg.R2AccessKeyID, cfg.R2SecretAccessKey, cfg.R2Bucket)
		if err != nil {
			log.Fatalf("R2 init error: %v", err)
		}
		mediaStore = r2
	}

	authenticator := auth.NewAuthenticator(cfg.TokenSecret, cfg.ChallengeTTL, cfg.TokenTTL)
	hub := relay.NewHub()
	api := httpapi.NewServer(cfg, store, authenticator, mediaStore, hub)

	workerDone := make(chan struct{})
	go func() { defer close(workerDone); api.RunCleanupWorker(ctx) }()
	defer func() { stop(); <-workerDone }()
	go func() {
		purgeTicker := time.NewTicker(cfg.PurgeInterval)
		defer purgeTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-purgeTicker.C:
				res, err := api.RunPurge(ctx)
				if err != nil {
					log.Printf("purge error: %v", err)
				} else if res.DeletedEnvelopes > 0 || res.DeletedPairCodes > 0 || res.EnqueuedDeletes > 0 || res.EnqueuedAborts > 0 {
					log.Printf("purge complete: envelopes=%d pairs=%d enqueued_deletes=%d enqueued_aborts=%d",
						res.DeletedEnvelopes, res.DeletedPairCodes, res.EnqueuedDeletes, res.EnqueuedAborts)
				}
			}
		}
	}()

	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           api.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		if cfg.TLSCertFile != "" {
			httpSrv.TLSConfig = &tls.Config{
				MinVersion: tls.VersionTLS13,
			}
			log.Printf("EasyChat relayd listening on %s (TLS 1.3 enabled, max_ttl=%s, bucket=%s)", cfg.ListenAddr, cfg.MaxTTL, cfg.R2Bucket)
			if err := httpSrv.ListenAndServeTLS(cfg.TLSCertFile, cfg.TLSKeyFile); err != nil && !errors.Is(err, http.ErrServerClosed) {
				log.Fatalf("https server error: %v", err)
			}
			return
		}
		log.Printf("EasyChat relayd listening on %s (max_ttl=%s, bucket=%s)", cfg.ListenAddr, cfg.MaxTTL, cfg.R2Bucket)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("http server error: %v", err)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutdownCtx)
	log.Printf("EasyChat relayd stopped")
}
