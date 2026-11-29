package apnskit

import (
	"context"
	"crypto/tls"
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

func poolTestConnOpts(t *testing.T, env *testEnv) connectionOptions {
	t.Helper()
	cfg, err := buildTLSConfig(env.clientOpts())
	if err != nil {
		t.Fatal(err)
	}
	return connectionOptions{
		host:           env.host,
		port:           env.port,
		tlsConfig:      func() *tls.Config { return cfg },
		closeAfterIdle: -1,
	}
}

// waitFor polls pool state (under the lock) until cond holds, failing on timeout.
func (p *pool) waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		p.mu.Lock()
		ok := cond()
		p.mu.Unlock()
		if ok {
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// G1: cancelling a creator that is waiting out the reconnect backoff must release
// its slot and wake a queued acquisition, rather than leaving the waiter stuck.
func TestPoolCancelledDelayedDialWakesWaiter(t *testing.T) {
	env := newTestEnv(t, false, nil)
	connOpts := poolTestConnOpts(t, env)
	var calls int32
	factory := func(ctx context.Context) (*connection, error) {
		if atomic.AddInt32(&calls, 1) == 1 {
			return nil, errors.New("forced first failure") // sets backoff delay
		}
		return dialConnection(ctx, connOpts)
	}
	p := newPool(factory, 1, noopLogger{})
	defer p.close()

	// First acquisition fails and arms the ~1s backoff.
	if _, err := p.acquire(context.Background()); err == nil {
		t.Fatal("expected first dial to fail")
	}

	// Second acquisition becomes the delayed creator (sleeps out the backoff).
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	done2 := make(chan error, 1)
	go func() { _, err := p.acquire(ctx2); done2 <- err }()
	p.waitFor(t, "creator reservation", func() bool { return p.pending == 1 })

	// Third acquisition queues as a waiter (capacity full, no usable connection).
	ctx3, cancel3 := context.WithCancel(context.Background())
	defer cancel3()
	done3 := make(chan error, 1)
	go func() { _, err := p.acquire(ctx3); done3 <- err }()
	p.waitFor(t, "queued waiter", func() bool { return len(p.waiters) == 1 })

	cancel2() // cancel the delayed creator

	// The freed slot must wake waiter3, which then dials successfully.
	select {
	case err := <-done3:
		if err != nil {
			t.Fatalf("waiter should have been served, got %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("waiter stuck: cancelled delayed dial did not wake it (G1)")
	}
	<-done2
}

// G2: replacement setup served to a queued waiter must run under that waiter's
// context, so cancelling the waiter stops the replacement instead of leaving an
// orphaned background dial holding a reservation.
func TestPoolWaiterCancellationStopsReplacement(t *testing.T) {
	env := newTestEnv(t, false, nil)
	_ = poolTestConnOpts(t, env)
	gate := make(chan struct{})
	var calls int32
	factory := func(ctx context.Context) (*connection, error) {
		if atomic.AddInt32(&calls, 1) == 1 {
			<-gate // hold the first creator pending until released
			return nil, errors.New("forced failure")
		}
		// Replacement dial: completes only when its caller cancels. If it runs on
		// context.Background() it never stops (orphaned).
		<-ctx.Done()
		return nil, ctx.Err()
	}
	p := newPool(factory, 1, noopLogger{})
	defer p.close()

	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	go p.acquire(ctx1) // creator1: pending in the factory
	p.waitFor(t, "creator reservation", func() bool { return p.pending == 1 })

	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	go p.acquire(ctx2) // waiter2: queued
	p.waitFor(t, "queued waiter", func() bool { return len(p.waiters) == 1 })

	close(gate) // creator1 fails -> serveNextWaiter serves waiter2
	// The replacement now holds the reservation and sleeps out the backoff.
	p.waitFor(t, "replacement started", func() bool { return p.pending == 1 && len(p.waiters) == 0 })

	cancel2() // must interrupt the replacement (G2)

	// With the fix the replacement observes ctx2 and releases its reservation;
	// without it, an orphaned background dial keeps pending == 1 forever.
	p.waitFor(t, "replacement reservation released", func() bool { return p.pending == 0 })
}
// X1: a full acquisition queue returns ErrOverload instead of growing unbounded.
func TestPoolQueueBoundOverload(t *testing.T) {
	gate := make(chan struct{})
	factory := func(ctx context.Context) (*connection, error) {
		<-gate
		return nil, errors.New("blocked")
	}
	p := newPool(factory, 1, noopLogger{})
	p.maxQueued = 1
	defer p.close()

	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	go p.acquire(ctx1) // creator
	p.waitFor(t, "creator reservation", func() bool { return p.pending == 1 })

	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	go p.acquire(ctx2) // waiter fills the queue
	p.waitFor(t, "queued waiter", func() bool { return len(p.waiters) == 1 })

	if _, err := p.acquire(context.Background()); !errors.Is(err, ErrOverload) {
		t.Fatalf("expected ErrOverload, got %v", err)
	}
	close(gate)
}

// X1: an acquisition that waits past its deadline returns context.DeadlineExceeded.
func TestPoolAcquireTimeout(t *testing.T) {
	factory := func(ctx context.Context) (*connection, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	p := newPool(factory, 1, noopLogger{})
	p.acquireTimeout = 100 * time.Millisecond
	defer p.close()

	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	go p.acquire(ctx1) // creator occupies the slot
	p.waitFor(t, "creator reservation", func() bool { return p.pending == 1 })

	if _, err := p.acquire(context.Background()); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded, got %v", err)
	}
}

// F4: the acquisition deadline bounds a cold dial, not just queue time.
func TestPoolAcquireTimeoutCoversColdDial(t *testing.T) {
	factory := func(ctx context.Context) (*connection, error) {
		<-ctx.Done() // stall until the deadline cancels the dial
		return nil, ctx.Err()
	}
	p := newPool(factory, 1, noopLogger{})
	p.acquireTimeout = 50 * time.Millisecond
	defer p.close()

	start := time.Now()
	_, err := p.acquire(context.Background())
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded, got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("cold dial not bounded by the acquisition deadline: %v", elapsed)
	}
}

// F5: a cancelled creator returns promptly instead of blocking on another
// caller's replacement acquisition.
func TestPoolCancelledCreatorReturnsPromptly(t *testing.T) {
	var calls int32
	factory := func(ctx context.Context) (*connection, error) {
		if atomic.AddInt32(&calls, 1) == 1 {
			return nil, errors.New("first fail") // arm backoff
		}
		<-ctx.Done() // replacement blocks until cancelled
		return nil, ctx.Err()
	}
	p := newPool(factory, 1, noopLogger{})
	defer p.close()

	_, _ = p.acquire(context.Background()) // arm the backoff

	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	done2 := make(chan error, 1)
	go func() { _, err := p.acquire(ctx2); done2 <- err }() // delayed creator
	p.waitFor(t, "creator reservation", func() bool { return p.pending == 1 })

	ctx3, cancel3 := context.WithCancel(context.Background())
	defer cancel3()
	go p.acquire(ctx3) // long-lived waiter
	p.waitFor(t, "queued waiter", func() bool { return len(p.waiters) == 1 })

	cancel2() // cancel the creator during backoff; replacement is blocked
	select {
	case <-done2:
		// prompt return (F5)
	case <-time.After(500 * time.Millisecond):
		t.Fatal("cancelled creator blocked on replacement acquisition (F5)")
	}
}
