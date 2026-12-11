import type { ApnsConnection } from "./connection";
import { AcquireTimeoutError, OverloadError, PoolClosedError, RequestCancelledError } from "./errors";
import type { Logger } from "./logger";
import type { ApnsClientMetricsListener } from "./metrics";

const MIN_CONNECT_DELAY_SECONDS = 1;
const MAX_CONNECT_DELAY_SECONDS = 60;

interface Waiter {
  resolve(connection: ApnsConnection): void;
  reject(error: unknown): void;
}

/**
 * A bounded pool of connections to the APNs gateway. While below capacity, every acquisition opens a new connection;
 * once full, acquisitions are spread over the open connections (each of which multiplexes many notifications).
 * Failed connection attempts back off exponentially, from one second up to a minute.
 */
export class ApnsConnectionPool {
  private readonly connections: ApnsConnection[] = [];
  private readonly pendingCreations = new Set<Promise<ApnsConnection>>();
  private readonly waiters: Waiter[] = [];
  private currentDelaySeconds = 0;
  private readonly pendingDelays = new Set<() => void>();
  private closed = false;
  private closePromise: Promise<void> | undefined;
  private readonly closeController = new AbortController();

  constructor(
    private readonly connectionFactory: (signal: AbortSignal) => Promise<ApnsConnection>,
    private readonly capacity: number,
    private readonly metricsListener: ApnsClientMetricsListener,
    private readonly logger: Logger,
    private readonly maxQueued = 0,
    private readonly acquireTimeoutMs = 0,
  ) {}

  acquire(signal?: AbortSignal): Promise<ApnsConnection> {
    if (this.closed) {
      return Promise.reject(new PoolClosedError());
    }
    if (signal?.aborted) {
      return Promise.reject(new RequestCancelledError(false));
    }

    if (this.connections.length + this.pendingCreations.size < this.capacity) {
      // The acquisition deadline covers cold dials too; the creation stays pool-owned even if this caller times out
      // or cancels.
      return this.withAcquireTimeout(this.createConnection(), signal);
    }

    const connection = this.pickUsableConnection();
    if (connection) {
      return Promise.resolve(connection);
    }

    // Bound the acquisition queue so work cannot grow without limit.
    if (this.maxQueued > 0 && this.waiters.length >= this.maxQueued) {
      this.metricsListener.handleAcquisitionOverload?.();
      return Promise.reject(new OverloadError());
    }

    let waiter: Waiter;
    const queued = new Promise<ApnsConnection>((resolve, reject) => {
      waiter = { resolve, reject };
      this.waiters.push(waiter);
    });
    return new Promise<ApnsConnection>((resolve, reject) => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      let onAbort: (() => void) | undefined;
      const removeWaiter = () => {
        const index = this.waiters.indexOf(waiter);
        if (index !== -1) this.waiters.splice(index, 1);
      };
      const cleanup = () => {
        clearTimeout(timer);
        if (signal && onAbort) signal.removeEventListener("abort", onAbort);
      };
      if (this.acquireTimeoutMs > 0) {
        timer = setTimeout(() => {
          removeWaiter();
          cleanup();
          reject(new AcquireTimeoutError(this.acquireTimeoutMs));
        }, this.acquireTimeoutMs);
      }
      if (signal) {
        onAbort = () => {
          removeWaiter();
          cleanup();
          reject(new RequestCancelledError(false));
        };
        if (signal.aborted) onAbort();
        else signal.addEventListener("abort", onAbort, { once: true });
      }
      queued.then(
        (c) => {
          cleanup();
          resolve(c);
        },
        (e) => {
          cleanup();
          reject(e);
        },
      );
    });
  }

  private withAcquireTimeout(promise: Promise<ApnsConnection>, signal?: AbortSignal): Promise<ApnsConnection> {
    if (this.acquireTimeoutMs <= 0 && !signal) {
      return promise;
    }
    return new Promise<ApnsConnection>((resolve, reject) => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      let onAbort: (() => void) | undefined;
      const cleanup = () => {
        clearTimeout(timer);
        if (signal && onAbort) signal.removeEventListener("abort", onAbort);
      };
      if (this.acquireTimeoutMs > 0) {
        timer = setTimeout(() => {
          cleanup();
          reject(new AcquireTimeoutError(this.acquireTimeoutMs));
        }, this.acquireTimeoutMs);
      }
      if (signal) {
        onAbort = () => {
          cleanup();
          reject(new RequestCancelledError(false));
        };
        if (signal.aborted) onAbort();
        else signal.addEventListener("abort", onAbort, { once: true });
      }
      promise.then(
        (v) => {
          cleanup();
          resolve(v);
        },
        (e) => {
          cleanup();
          reject(e);
        },
      );
    });
  }

  /** Closes every connection, waiting for in-flight notifications, and fails any pending acquisitions. */
  close(): Promise<void> {
    if (!this.closePromise) {
      this.closed = true;
      // Abort owned setup so a hanging connection attempt cannot block shutdown.
      this.closeController.abort();
      for (const wake of this.pendingDelays) wake();
      // Settle waiting acquisitions immediately, not after setups drain.
      for (const waiter of this.waiters.splice(0)) waiter.reject(new PoolClosedError());
      this.closePromise = (async () => {
        await Promise.all(this.connections.map((connection) => connection.close()));
        await Promise.allSettled([...this.pendingCreations]);
      })();
    }
    return this.closePromise;
  }

  private createConnection(): Promise<ApnsConnection> {
    const delaySeconds = this.currentDelaySeconds;

    const creation = (async () => {
      if (delaySeconds > 0) {
        this.logger.debug(`Delaying connection attempt by ${delaySeconds} s.`);
        await new Promise<void>((resolve) => {
          const wake = () => {
            clearTimeout(timer);
            this.pendingDelays.delete(wake);
            resolve();
          };
          const timer = setTimeout(wake, delaySeconds * 1000);
          this.pendingDelays.add(wake);
        });
      }
      if (this.closed) throw new PoolClosedError();
      return this.connectionFactory(this.closeController.signal);
    })().then(
      async (connection) => {
        this.currentDelaySeconds = 0;
        if (this.closed) {
          // Await late cleanup inside the tracked creation so pool.close() waits for it; keep the creation pending
          // until cleanup completes.
          try {
            await connection.close();
          } finally {
            this.pendingCreations.delete(creation);
          }
          throw new PoolClosedError();
        }
        this.pendingCreations.delete(creation);
        this.connections.push(connection);
        connection.onClose(() => this.removeConnection(connection));
        connection.onCapacityReleased = () => this.serveWaiters();
        this.metricsListener.handleConnectionAdded?.();
        this.logger.debug("Created APNs connection.");
        this.serveWaiters();
        return connection;
      },
      (error: unknown) => {
        this.pendingCreations.delete(creation);
        if (!(error instanceof PoolClosedError)) {
          this.currentDelaySeconds = Math.max(
            Math.min(delaySeconds * 2, MAX_CONNECT_DELAY_SECONDS),
            MIN_CONNECT_DELAY_SECONDS,
          );
          this.metricsListener.handleConnectionCreationFailed?.();
          this.logger.warn("Failed to create APNs connection.", error);
        }
        // This acquisition is over, and its caller never got a connection to use. Give the next waiter a turn.
        this.serveNextWaiter();
        throw error;
      },
    );

    this.pendingCreations.add(creation);
    return creation;
  }

  private pickUsableConnection(): ApnsConnection | undefined {
    let best: ApnsConnection | undefined;
    for (const connection of this.connections) {
      // Capacity-aware: never select a healthy but saturated connection.
      if (
        connection.isUsable &&
        connection.hasStreamCapacity &&
        (best === undefined || connection.inFlight < best.inFlight)
      ) {
        best = connection;
      }
    }
    return best;
  }

  private removeConnection(connection: ApnsConnection): void {
    const index = this.connections.indexOf(connection);
    if (index === -1) return;
    this.connections.splice(index, 1);
    this.metricsListener.handleConnectionRemoved?.();
    this.logger.debug("Removed APNs connection from pool.");
    this.serveNextWaiter();
  }

  private serveWaiters(): void {
    while (this.waiters.length > 0) {
      const connection = this.pickUsableConnection();
      if (!connection) return;
      this.waiters.shift()?.resolve(connection);
    }
  }

  private serveNextWaiter(): void {
    if (this.closed) return;
    const waiter = this.waiters.shift();
    if (waiter) {
      this.acquire().then(waiter.resolve, waiter.reject);
    }
  }
}
