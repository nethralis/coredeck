package wa

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// ErrAvatarNotFound indicates that a user/group has no avatar or privacy hides it.
var ErrAvatarNotFound = errors.New("avatar_not_found")

// AvatarFetcher fetches raw avatar JPEG bytes from upstream (WhatsApp) on cache miss.
type AvatarFetcher func(ctx context.Context, jid string) ([]byte, error)

// AvatarCache stores lazy-loaded WhatsApp profile pictures on disk with a 24h positive TTL
// and an in-memory 30m negative cache TTL so missing/private avatars never spam WhatsApp servers.
type AvatarCache struct {
	dir      string
	diskTTL  time.Duration
	negTTL   time.Duration
	now      func() time.Time
	mu       sync.Mutex
	negCache map[string]time.Time
}

func NewAvatarCache(dir string, diskTTL, negTTL time.Duration, clock func() time.Time) *AvatarCache {
	if diskTTL <= 0 {
		diskTTL = 24 * time.Hour
	}
	if negTTL <= 0 {
		negTTL = 30 * time.Minute
	}
	if clock == nil {
		clock = time.Now
	}
	return &AvatarCache{
		dir:      dir,
		diskTTL:  diskTTL,
		negTTL:   negTTL,
		now:      clock,
		negCache: make(map[string]time.Time),
	}
}

func (c *AvatarCache) diskPathFor(key string) string {
	h := sha256.Sum256([]byte(key))
	return filepath.Join(c.dir, hex.EncodeToString(h[:])+".jpg")
}

// Get returns cached JPEG bytes if fresh on disk, ErrAvatarNotFound immediately if negative-cached,
// or invokes fetcher lazily on miss and caches the outcome (positive on disk or negative in memory).
func (c *AvatarCache) Get(ctx context.Context, jid string, fetcher AvatarFetcher) ([]byte, error) {
	key := strings.ToLower(strings.TrimSpace(jid))
	if key == "" {
		return nil, ErrAvatarNotFound
	}
	now := c.now()
	diskPath := c.diskPathFor(key)

	// 1. Check disk cache first (zero WhatsApp requests!)
	if st, err := os.Stat(diskPath); err == nil && !st.IsDir() && st.Size() > 0 {
		if now.Sub(st.ModTime()) < c.diskTTL {
			if raw, err := os.ReadFile(diskPath); err == nil && len(raw) > 0 {
				return raw, nil
			}
		}
	}

	// 2. Check negative cache TTL (zero WhatsApp requests!)
	c.mu.Lock()
	if exp, ok := c.negCache[key]; ok {
		if now.Before(exp) {
			c.mu.Unlock()
			return nil, ErrAvatarNotFound
		}
		delete(c.negCache, key)
	}
	c.mu.Unlock()

	if fetcher == nil {
		return nil, ErrAvatarNotFound
	}

	// 3. Lazy upstream fetch
	raw, err := fetcher(ctx, jid)
	if err != nil || len(raw) == 0 {
		c.mu.Lock()
		c.negCache[key] = c.now().Add(c.negTTL)
		c.mu.Unlock()
		return nil, ErrAvatarNotFound
	}

	// 4. Persist to disk cache
	_ = os.MkdirAll(c.dir, 0o755)
	_ = os.WriteFile(diskPath, raw, 0o600)
	_ = os.Chtimes(diskPath, now, now)

	c.mu.Lock()
	delete(c.negCache, key)
	c.mu.Unlock()
	return raw, nil
}
