package guard

import (
	"testing"
	"time"
)

func TestSendRateLimiterBurstAndSustained15PerMinute(t *testing.T) {
	now := time.Date(2026, 12, 30, 10, 0, 0, 0, time.UTC)
	rl := NewSendRateLimiter(func() time.Time { return now })

	// Burst cap: 5 immediate sends allowed
	for i := 0; i < MaxSendBurst; i++ {
		ok, retry := rl.Allow(1)
		if !ok || retry != 0 {
			t.Fatalf("burst send %d should succeed, got ok=%v retry=%v", i+1, ok, retry)
		}
	}

	// 6th immediate send MUST be rejected with retryAfter ~ 4s (60/15)
	ok, retry := rl.Allow(1)
	if ok {
		t.Fatalf("6th immediate send must be rate limited (burst <= 5)")
	}
	if retry <= 0 || retry > 5*time.Second {
		t.Fatalf("expected retry around 4s, got %v", retry)
	}

	// Advance 4 seconds -> 1 token refills (15/min = 1 per 4s)
	now = now.Add(4 * time.Second)
	ok, _ = rl.Allow(1)
	if !ok {
		t.Fatalf("send after 4s refill should succeed")
	}

	// Immediate next send fails again
	ok, _ = rl.Allow(1)
	if ok {
		t.Fatalf("extra send without refill must fail")
	}

	// Over a full 60s window starting from empty, max 15 sends allowed
	now = now.Add(60 * time.Second) // caps at burst=5
	if got := rl.Remaining(); got != MaxSendBurst {
		t.Fatalf("tokens must cap at burst %d, got %d", MaxSendBurst, got)
	}
}

func TestValidateForwardTargetsMaxFive(t *testing.T) {
	valid, ok := ValidateForwardTargets([]string{"1@s.whatsapp.net", "2@s.whatsapp.net", "3@s.whatsapp.net", "4@s.whatsapp.net", "5@s.whatsapp.net"})
	if !ok || len(valid) != 5 {
		t.Fatalf("expected 5 targets valid, got ok=%v len=%d", ok, len(valid))
	}

	// Deduplicates duplicates
	deduped, ok := ValidateForwardTargets([]string{"1@s.whatsapp.net", "1@s.whatsapp.net", "2@s.whatsapp.net"})
	if !ok || len(deduped) != 2 {
		t.Fatalf("expected deduped len 2, got ok=%v len=%d", ok, len(deduped))
	}

	// 6 unique targets MUST fail
	_, ok = ValidateForwardTargets([]string{"1@s.whatsapp.net", "2@s.whatsapp.net", "3@s.whatsapp.net", "4@s.whatsapp.net", "5@s.whatsapp.net", "6@s.whatsapp.net"})
	if ok {
		t.Fatalf("6 forward targets must be rejected (max 5)")
	}

	// Empty targets MUST fail
	_, ok = ValidateForwardTargets(nil)
	if ok {
		t.Fatalf("empty forward targets must be rejected")
	}
}

func TestCanEditMessage15MinuteWindow(t *testing.T) {
	base := time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)
	sentUnix := base.Unix()

	if !CanEditMessage(sentUnix, base.Add(14*time.Minute+59*time.Second)) {
		t.Fatalf("message at 14m59s should be editable")
	}
	if !CanEditMessage(sentUnix, base.Add(15*time.Minute)) {
		t.Fatalf("message at exact 15m should be editable")
	}
	if CanEditMessage(sentUnix, base.Add(15*time.Minute+1*time.Second)) {
		t.Fatalf("message past 15m MUST NOT be editable")
	}
	if rem := EditRemainingSeconds(sentUnix, base.Add(16*time.Minute)); rem != 0 {
		t.Fatalf("expected 0 remaining seconds past 15m, got %d", rem)
	}
}
