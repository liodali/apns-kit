package apnskit

import (
	"testing"
	"time"
)

// X6: invalid ports are rejected.
func TestInvalidPortRejected(t *testing.T) {
	env := newTestEnv(t, false, nil)
	for _, p := range []int{-1, 70000} {
		opts := env.clientOpts()
		opts.Port = p
		if _, err := NewClient(opts); err == nil {
			t.Fatalf("expected port %d to be rejected", p)
		}
	}
}

// X2: reconnect jitter stays within [d/2, d].
func TestJitterDelayBounds(t *testing.T) {
	d := time.Second
	for i := 0; i < 1000; i++ {
		got := jitterDelay(d)
		if got < d/2 || got > d {
			t.Fatalf("jitter out of bounds: %v (want [%v, %v])", got, d/2, d)
		}
	}
	if jitterDelay(0) != 0 {
		t.Fatal("zero delay must be unchanged")
	}
}