import { AcquireTimeoutError, OverloadError, PoolClosedError } from "./errors.js";
const MIN_CONNECT_DELAY_SECONDS = 1;
const MAX_CONNECT_DELAY_SECONDS = 60;
/**
 * A bounded pool of connections to the APNs gateway. While below capacity, every acquisition opens a new connection;
 * once full, acquisitions are spread over the open connections (each of which multiplexes many notifications).
 * Failed connection attempts back off exponentially, from one second up to a minute.
 */
export class ApnsConnectionPool {
    connectionFactory;
    capacity;
    metricsListener;
    logger;
    connections = [];
    pendingCreations = new Set();
    waiters = [];
    currentDelaySeconds = 0;
    pendingDelays = new Set();
    closed = false;
    closePromise;
    maxQueued;
    acquireTimeoutMs;
    closeController = new AbortController();
    constructor(connectionFactory, capacity, metricsListener, logger, maxQueued = 0, acquireTimeoutMs = 0) {
        this.connectionFactory = connectionFactory;
        this.capacity = capacity;
        this.metricsListener = metricsListener;
        this.logger = logger;
        this.maxQueued = maxQueued;
        this.acquireTimeoutMs = acquireTimeoutMs;
    }
    acquire() {
        if (this.closed) {
            return Promise.reject(new PoolClosedError());
        }
        if (this.connections.length + this.pendingCreations.size < this.capacity) {
            // The acquisition deadline covers cold dials too; the creation stays
            // pool-owned even if this caller times out.
            return this.withAcquireTimeout(this.createConnection());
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
        let waiter;
        const queued = new Promise((resolve, reject) => {
            waiter = { resolve, reject };
            this.waiters.push(waiter);
        });
        if (this.acquireTimeoutMs <= 0) {
            return queued;
        }
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                const index = this.waiters.indexOf(waiter);
                if (index !== -1)
                    this.waiters.splice(index, 1);
                reject(new AcquireTimeoutError(this.acquireTimeoutMs));
            }, this.acquireTimeoutMs);
            queued.then((c) => { clearTimeout(timer); resolve(c); }, (e) => { clearTimeout(timer); reject(e); });
        });
    }
    withAcquireTimeout(promise) {
        if (this.acquireTimeoutMs <= 0) {
            return promise;
        }
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => reject(new AcquireTimeoutError(this.acquireTimeoutMs)), this.acquireTimeoutMs);
            promise.then((v) => { clearTimeout(timer); resolve(v); }, (e) => { clearTimeout(timer); reject(e); });
        });
    }
    /** Closes every connection, waiting for in-flight notifications, and fails any pending acquisitions. */
    close() {
        if (!this.closePromise) {
            this.closed = true;
            // Abort owned setup so a hanging connection attempt cannot block shutdown.
            this.closeController.abort();
            for (const wake of this.pendingDelays)
                wake();
            // Settle waiting acquisitions immediately, not after setups drain.
            for (const waiter of this.waiters.splice(0))
                waiter.reject(new PoolClosedError());
            this.closePromise = (async () => {
                await Promise.all(this.connections.map((connection) => connection.close()));
                await Promise.allSettled([...this.pendingCreations]);
            })();
        }
        return this.closePromise;
    }
    createConnection() {
        const delaySeconds = this.currentDelaySeconds;
        const creation = (async () => {
            if (delaySeconds > 0) {
                this.logger.debug(`Delaying connection attempt by ${delaySeconds} s.`);
                await new Promise((resolve) => {
                    const wake = () => {
                        clearTimeout(timer);
                        this.pendingDelays.delete(wake);
                        resolve();
                    };
                    const timer = setTimeout(wake, delaySeconds * 1000);
                    this.pendingDelays.add(wake);
                });
            }
            if (this.closed)
                throw new PoolClosedError();
            return this.connectionFactory(this.closeController.signal);
        })().then(async (connection) => {
            this.currentDelaySeconds = 0;
            if (this.closed) {
                // Await late cleanup inside the tracked creation so pool.close()
                // waits for it; keep the creation pending until cleanup completes.
                try {
                    await connection.close();
                }
                finally {
                    this.pendingCreations.delete(creation);
                }
                throw new PoolClosedError();
            }
            this.pendingCreations.delete(creation);
            this.connections.push(connection);
            connection.onClose(() => this.removeConnection(connection));
            this.metricsListener.handleConnectionAdded?.();
            this.logger.debug("Created APNs connection.");
            this.serveWaiters();
            return connection;
        }, (error) => {
            this.pendingCreations.delete(creation);
            if (!(error instanceof PoolClosedError)) {
                this.currentDelaySeconds = Math.max(Math.min(delaySeconds * 2, MAX_CONNECT_DELAY_SECONDS), MIN_CONNECT_DELAY_SECONDS);
                this.metricsListener.handleConnectionCreationFailed?.();
                this.logger.warn("Failed to create APNs connection.", error);
            }
            // This acquisition is over, and its caller never got a connection to use. Give the next waiter a turn.
            this.serveNextWaiter();
            throw error;
        });
        this.pendingCreations.add(creation);
        return creation;
    }
    pickUsableConnection() {
        let best;
        for (const connection of this.connections) {
            if (connection.isUsable && (best === undefined || connection.inFlight < best.inFlight)) {
                best = connection;
            }
        }
        return best;
    }
    removeConnection(connection) {
        const index = this.connections.indexOf(connection);
        if (index === -1)
            return;
        this.connections.splice(index, 1);
        this.metricsListener.handleConnectionRemoved?.();
        this.logger.debug("Removed APNs connection from pool.");
        this.serveNextWaiter();
    }
    serveWaiters() {
        while (this.waiters.length > 0) {
            const connection = this.pickUsableConnection();
            if (!connection)
                return;
            this.waiters.shift()?.resolve(connection);
        }
    }
    serveNextWaiter() {
        if (this.closed)
            return;
        const waiter = this.waiters.shift();
        if (waiter) {
            this.acquire().then(waiter.resolve, waiter.reject);
        }
    }
}
