package wa

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"go.mau.fi/whatsmeow/types"
)

func TestResolveBestContactNamePriority(t *testing.T) {
	if got := ResolveBestContactName(types.ContactInfo{
		FullName: "Budi Santoso", FirstName: "Budi", BusinessName: "Budi Tech", PushName: "budz",
	}); got != "Budi Santoso" {
		t.Fatalf("expected FullName first, got %q", got)
	}
	if got := ResolveBestContactName(types.ContactInfo{
		FirstName: "Budi", BusinessName: "Budi Tech", PushName: "budz",
	}); got != "Budi" {
		t.Fatalf("expected FirstName second, got %q", got)
	}
	if got := ResolveBestContactName(types.ContactInfo{
		BusinessName: "Budi Tech", PushName: "budz",
	}); got != "Budi Tech" {
		t.Fatalf("expected BusinessName third, got %q", got)
	}
	if got := ResolveBestContactName(types.ContactInfo{
		PushName: "budz",
	}); got != "budz" {
		t.Fatalf("expected PushName fourth, got %q", got)
	}
	// Must never return raw @lid
	if got := ResolveBestContactName(types.ContactInfo{
		FullName: "12345@lid", PushName: "Real Push",
	}); got != "Real Push" {
		t.Fatalf("expected raw @lid skipped, got %q", got)
	}
}

func TestAvatarCacheDiskTTLAndNegativeCacheTTL(t *testing.T) {
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	cache := NewAvatarCache(filepath.Join(t.TempDir(), "avatars"), 24*time.Hour, 30*time.Minute, func() time.Time { return now })

	fetchCalls := 0
	// 1. Missing avatar -> negative cached for 30m, ZERO upstream spam on retries
	missingFetcher := func(ctx context.Context, jid string) ([]byte, error) {
		fetchCalls++
		return nil, ErrAvatarNotFound
	}
	for i := 0; i < 5; i++ {
		_, err := cache.Get(context.Background(), "628111@s.whatsapp.net", missingFetcher)
		if !errors.Is(err, ErrAvatarNotFound) {
			t.Fatalf("call %d expected ErrAvatarNotFound, got %v", i, err)
		}
	}
	if fetchCalls != 1 {
		t.Fatalf("negative cache failed: expected exactly 1 upstream call, got %d", fetchCalls)
	}

	// 2. Advance 31m -> negative cache expires, fetch succeeds & caches to disk!
	now = now.Add(31 * time.Minute)
	fakeJPEG := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10}
	okFetcher := func(ctx context.Context, jid string) ([]byte, error) {
		fetchCalls++
		return fakeJPEG, nil
	}
	b1, err := cache.Get(context.Background(), "628111@s.whatsapp.net", okFetcher)
	if err != nil || len(b1) != len(fakeJPEG) {
		t.Fatalf("expected JPEG bytes after neg-cache expiry, got len=%d err=%v", len(b1), err)
	}
	if fetchCalls != 2 {
		t.Fatalf("expected 2 total fetch calls, got %d", fetchCalls)
	}

	// 3. Subsequent calls within 24h hit disk cache -> ZERO upstream calls!
	for i := 0; i < 4; i++ {
		b2, err := cache.Get(context.Background(), "628111@s.whatsapp.net", okFetcher)
		if err != nil || len(b2) != len(fakeJPEG) {
			t.Fatalf("disk hit %d failed: %v", i, err)
		}
	}
	if fetchCalls != 2 {
		t.Fatalf("disk cache failed: expected fetchCalls to remain 2, got %d", fetchCalls)
	}
}

func TestIsAnimatedWebP(t *testing.T) {
	staticWebP := []byte("RIFF\x10\x00\x00\x00WEBPVP8 \x04\x00\x00\x00test")
	if IsAnimatedWebP(staticWebP) {
		t.Fatalf("expected static WebP to return false")
	}
	animWebP := []byte("RIFF\x20\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x02ANIM\x06\x00\x00\x00")
	if !IsAnimatedWebP(animWebP) {
		t.Fatalf("expected animated WebP to return true")
	}
}
