package guard

import (
	"sync"
	"time"
)

const (
	// MaxSendsPerMinute enforces anti-ban human-paced sending (15 sends / 60s).
	MaxSendsPerMinute = 15
	// MaxSendBurst caps instantaneous bursts strictly at <= 5 messages.
	MaxSendBurst = 5
	// MaxForwardTargets strictly caps message forwarding to at most 5 chats.
	MaxForwardTargets = 5
	// MaxEditWindow enforces WhatsApp's 15-minute edit window.
	MaxEditWindow = 15 * time.Minute
)

// SendRateLimiter implements a thread-safe token bucket enforcing anti-ban send limits:
// refill = 15 tokens / minute (0.25 tokens/sec), burst capacity = 5 tokens.
type SendRateLimiter struct {
	mu           sync.Mutex
	capacity     float64
	tokens       float64
	refillPerSec float64
	lastRefill   time.Time
	nowFn        func() time.Time
}

// NewSendRateLimiter creates a rate limiter with default anti-ban limits (15/min, burst 5).
func NewSendRateLimiter(nowFn func() time.Time) *SendRateLimiter {
	if nowFn == nil {
		nowFn = time.Now
	}
	return &SendRateLimiter{
		capacity:     float64(MaxSendBurst),
		tokens:       float64(MaxSendBurst),
		refillPerSec: float64(MaxSendsPerMinute) / 60.0,
		lastRefill:   nowFn(),
		nowFn:        nowFn,
	}
}

// Allow attempts to consume `cost` tokens (typically 1 for single send, N for forward).
// Returns (allowed, retryAfter). Never blocks.
func (l *SendRateLimiter) Allow(cost int) (bool, time.Duration) {
	if cost <= 0 {
		cost = 1
	}
	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.nowFn()
	if now.After(l.lastRefill) {
		elapsed := now.Sub(l.lastRefill).Seconds()
		l.tokens += elapsed * l.refillPerSec
		if l.tokens > l.capacity {
			l.tokens = l.capacity
		}
		l.lastRefill = now
	}

	needed := float64(cost)
	if l.tokens >= needed {
		l.tokens -= needed
		return true, 0
	}

	missing := needed - l.tokens
	waitSec := missing / l.refillPerSec
	return false, time.Duration(waitSec * float64(time.Second))
}

// Remaining returns the current integer token count available immediately.
func (l *SendRateLimiter) Remaining() int {
	l.mu.Lock()
	defer l.mu.Unlock()

	now := l.nowFn()
	if now.After(l.lastRefill) {
		elapsed := now.Sub(l.lastRefill).Seconds()
		l.tokens += elapsed * l.refillPerSec
		if l.tokens > l.capacity {
			l.tokens = l.capacity
		}
		l.lastRefill = now
	}
	return int(l.tokens)
}

// ValidateForwardTargets enforces the strict anti-ban cap of max 5 chats per forward.
func ValidateForwardTargets(targets []string) ([]string, bool) {
	seen := make(map[string]struct{}, len(targets))
	clean := make([]string, 0, len(targets))
	for _, t := range targets {
		if t == "" {
			continue
		}
		if _, dup := seen[t]; dup {
			continue
		}
		seen[t] = struct{}{}
		clean = append(clean, t)
	}
	if len(clean) == 0 || len(clean) > MaxForwardTargets {
		return clean, false
	}
	return clean, true
}

// CanEditMessage returns true strictly when now - sentAt <= 15 minutes (and sentAt is valid).
func CanEditMessage(sentAtUnix int64, now time.Time) bool {
	if sentAtUnix <= 0 {
		return false
	}
	sentAt := time.Unix(sentAtUnix, 0)
	if now.Before(sentAt) {
		return true
	}
	return now.Sub(sentAt) <= MaxEditWindow
}

// EditRemainingSeconds returns remaining seconds in the 15-minute edit window (0 if expired).
func EditRemainingSeconds(sentAtUnix int64, now time.Time) int {
	if sentAtUnix <= 0 {
		return 0
	}
	rem := MaxEditWindow - now.Sub(time.Unix(sentAtUnix, 0))
	if rem <= 0 {
		return 0
	}
	return int(rem.Seconds())
}
