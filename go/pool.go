package apnskit

import (
	"context"
	"math/rand"
	"sync"
	"time"
)

const (
	minConnectDelay = 1 * time.Second
	maxConnectDelay = 60 * time.Second
)

type acquireResult struct {
	c   *connection
	err error
}

// waiter is a queued acquisition. It carries the caller's context so replacement
// setup is bounded by that caller's cancellation rather than running orphaned on
// context.Background() (G2).
type waiter struct {
	ch  chan acquireResult
	ctx context.Context
}

// pool is a bounded pool of connections. While below capacity, every acquisition
// opens a new connection; once full, acquisitions spread over open connections.
// Failed connection attempts back off exponentially from 1s to 60s.
type pool struct {
	factory  func(ctx context.Context) (*connection, error)
	capacity int
	logger   Logger

	mu          sync.Mutex
	connections []*connection
	pending     int
	waiters     []waiter
	delay       time.Duration
	closed      bool

	maxQueued      int           // 0 = unbounded (X1)
	acquireTimeout time.Duration // 0 = no deadline (X1)

	// Pool-owned lifetime for replacement waiter servicing (F5).
	ctx          context.Context
	cancel       context.CancelFunc
	replacements sync.WaitGroup
}

func newPool(factory func(ctx context.Context) (*connection, error), capacity int, logger Logger) *pool {
	ctx, cancel := context.WithCancel(context.Background())
	return &pool{factory: factory, capacity: capacity, logger: logger, ctx: ctx, cancel: cancel}
}

func (p *pool) acquire(ctx context.Context) (*connection, error) {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil, ErrPoolClosed
	}
	if len(p.connections)+p.pending < p.capacity {
		p.pending++
		p.mu.Unlock()
		// The acquisition deadline covers cold dials too, not just queue time (F4).
		if p.acquireTimeout > 0 {
			var cancel context.CancelFunc
			ctx, cancel = context.WithTimeout(ctx, p.acquireTimeout)
			defer cancel()
		}
		return p.create(ctx)
	}
	if c := p.pick(); c != nil {
		p.mu.Unlock()
		return c, nil
	}
	// Bound the acquisition queue so work cannot grow without limit (X1).
	if p.maxQueued > 0 && len(p.waiters) >= p.maxQueued {
		p.mu.Unlock()
		return nil, ErrOverload
	}
	// Bound how long this acquisition waits for a connection (X1).
	waitCtx := ctx
	if p.acquireTimeout > 0 {
		var cancel context.CancelFunc
		waitCtx, cancel = context.WithTimeout(ctx, p.acquireTimeout)
		defer cancel()
	}
	ch := make(chan acquireResult, 1)
	p.waiters = append(p.waiters, waiter{ch: ch, ctx: waitCtx})
	p.mu.Unlock()

	select {
	case res := <-ch:
		return res.c, res.err
	case <-waitCtx.Done():
		p.mu.Lock()
		for i, w := range p.waiters {
			if w.ch == ch {
				p.waiters = append(p.waiters[:i], p.waiters[i+1:]...)
				break
			}
		}
		p.mu.Unlock()
		return nil, waitCtx.Err()
	}
}

func (p *pool) create(ctx context.Context) (*connection, error) {
	p.mu.Lock()
	delay := p.delay
	p.mu.Unlock()

	if delay > 0 {
		sleepFor := jitterDelay(delay)
		p.logger.Debug("delaying connection attempt", "delay", sleepFor)
		select {
		case <-time.After(sleepFor):
		case <-ctx.Done():
			p.mu.Lock()
			p.pending--
			p.mu.Unlock()
			// A slot freed; wake a queued acquisition (G1).
			p.serveNextWaiter()
			return nil, ctx.Err()
		}
	}

	c, err := p.factory(ctx)

	p.mu.Lock()
	p.pending--
	if err != nil {
		if !p.closed {
			p.delay = nextDelay(delay)
		}
		p.mu.Unlock()
		p.logger.Warn("failed to create APNs connection", "error", err)
		p.serveNextWaiter()
		return nil, err
	}
	p.delay = 0
	if p.closed {
		p.mu.Unlock()
		c.close()
		return nil, ErrPoolClosed
	}
	p.connections = append(p.connections, c)
	c.onCapacityReleased = p.serveWaiters
	c.onClose(func() { p.remove(c) })
	p.mu.Unlock()
	p.serveWaiters()
	return c, nil
}

func nextDelay(delay time.Duration) time.Duration {
	doubled := delay * 2
	if doubled < minConnectDelay {
		return minConnectDelay
	}
	if doubled > maxConnectDelay {
		return maxConnectDelay
	}
	return doubled
}

// jitterDelay applies bounded "equal jitter" to a reconnect backoff: the result
// is in [d/2, d], spreading synchronized reconnect bursts (X2).
func jitterDelay(d time.Duration) time.Duration {
	if d <= 0 {
		return d
	}
	half := d / 2
	return half + time.Duration(rand.Int63n(int64(d-half)+1))
}

func (p *pool) pick() *connection {
	var best *connection
	for _, c := range p.connections {
		// Capacity-aware (B2): never select a healthy but saturated connection.
		if c.usable() && c.hasStreamCapacity() && (best == nil || c.inFlight.Load() < best.inFlight.Load()) {
			best = c
		}
	}
	return best
}

func (p *pool) remove(c *connection) {
	p.mu.Lock()
	for i, cc := range p.connections {
		if cc == c {
			p.connections = append(p.connections[:i], p.connections[i+1:]...)
			break
		}
	}
	p.mu.Unlock()
	p.serveNextWaiter()
}

func (p *pool) serveWaiters() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for len(p.waiters) > 0 {
		c := p.pick()
		if c == nil {
			return
		}
		w := p.waiters[0]
		p.waiters = p.waiters[1:]
		w.ch <- acquireResult{c: c}
	}
}

func (p *pool) serveNextWaiter() {
	p.mu.Lock()
	if p.closed || len(p.waiters) == 0 {
		p.mu.Unlock()
		return
	}
	w := p.waiters[0]
	p.waiters = p.waiters[1:]
	// Track the replacement under the lock (only while open) so Add cannot race
	// close's Wait (F5).
	p.replacements.Add(1)
	p.mu.Unlock()
	// Replacement work is pool-owned and tracked, so the completed caller returns
	// promptly instead of blocking on another caller's acquisition (F5). It runs
	// under the waiter's context (G2) and stops on pool shutdown.
	go func() {
		defer p.replacements.Done()
		ctx, cancel := context.WithCancel(w.ctx)
		stop := context.AfterFunc(p.ctx, cancel)
		defer stop()
		defer cancel()
		c, err := p.acquire(ctx)
		w.ch <- acquireResult{c: c, err: err}
	}()
}

func (p *pool) close() {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	conns := append([]*connection(nil), p.connections...)
	waiters := p.waiters
	p.waiters = nil
	p.mu.Unlock()

	// Stop and drain tracked replacement work before settling waiters (F5).
	p.cancel()
	p.replacements.Wait()

	var wg sync.WaitGroup
	for _, c := range conns {
		wg.Add(1)
		go func(c *connection) { defer wg.Done(); c.close() }(c)
	}
	wg.Wait()
	for _, w := range waiters {
		w.ch <- acquireResult{err: ErrPoolClosed}
	}
}
