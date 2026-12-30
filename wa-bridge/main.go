package main

import (
	"context"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"coredeck.local/wa-bridge/internal/api"
	"coredeck.local/wa-bridge/internal/wa"
)

func main() {
	var (
		port    = flag.Int("port", 51825, "Loopback HTTP/WS port on 127.0.0.1")
		dataDir = flag.String("data-dir", "", "Directory for wa-session.db and wa-messages.db (default %LOCALAPPDATA%\\CoreDeck\\wa)")
		token   = flag.String("token", "", "Per-launch bearer token (falls back to COREDECK_WA_TOKEN env)")
	)
	flag.Parse()

	resolvedDir := *dataDir
	if resolvedDir == "" {
		localAppData := os.Getenv("LOCALAPPDATA")
		if localAppData == "" {
			home, _ := os.UserHomeDir()
			localAppData = filepath.Join(home, ".coredeck")
		}
		resolvedDir = filepath.Join(localAppData, "CoreDeck", "wa")
	}

	authToken := *token
	if authToken == "" {
		authToken = os.Getenv("COREDECK_WA_TOKEN")
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	client, err := wa.NewClient(ctx, resolvedDir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "wa-bridge init failed: %v\n", err)
		os.Exit(1)
	}
	defer client.Close()

	srv := api.NewServer(client, authToken)
	addr := fmt.Sprintf("127.0.0.1:%d", *port)
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "wa-bridge listen %s failed: %v\n", addr, err)
		os.Exit(1)
	}

	httpSrv := &http.Server{
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		<-ctx.Done()
		shutCtx, shutCancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer shutCancel()
		_ = httpSrv.Shutdown(shutCtx)
	}()

	fmt.Printf("coredeck-wa-bridge listening on http://%s (dataDir=%s)\n", addr, resolvedDir)
	if err := httpSrv.Serve(ln); err != nil && err != http.ErrServerClosed {
		fmt.Fprintf(os.Stderr, "wa-bridge serve error: %v\n", err)
		os.Exit(1)
	}
}
