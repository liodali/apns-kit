import { describe, expect, test } from "bun:test";
import { ApnsConnectionPool } from "../src/pool.js";
import { AcquireTimeoutError, PoolClosedError } from "../src/index.js";

const noopLogger = { debug() { }, warn() { }, info() { } };
const delay = (ms) => new Promise((r) => setTimeout(r, ms));

// A factory that hangs until its abort signal fires (mirrors ApnsConnection.connect).
const hangingFactory = (signal) => new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(new PoolClosedError());
    signal?.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
});

const makeFakeConnection = () => {
    let listener;
    return {
        isUsable: true,
        inFlight: 0,
        onClose(l) { listener = l; },
        async close() { listener?.(); },
    };
};

describe("JS shutdown settlement and owned setup cleanup", () => {
    test("close settles waiting acquisitions promptly and aborts hanging setup", async () => {
        const pool = new ApnsConnectionPool(hangingFactory, 1, {}, noopLogger, 0, 0);
        const first = pool.acquire(); // pending creation that hangs
        const second = pool.acquire(); // queued waiter
        const closing = pool.close();
        // The waiter must settle immediately, not block behind the hanging setup.
        await expect(second).rejects.toBeInstanceOf(PoolClosedError);
        // close must not hang on the never-settling factory (abort signal cleans it up).
        await closing;
        await expect(first).rejects.toBeInstanceOf(PoolClosedError);
    });

    test("acquisition timeout then LATE connection success then shutdown", async () => {
        let resolveLate;
        const lateFactory = (signal) => new Promise((resolve, reject) => {
            resolveLate = resolve;
            signal?.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
        });
        const pool = new ApnsConnectionPool(lateFactory, 1, {}, noopLogger, 0, 30);
        // The caller times out, but the creation stays pool-owned.
        await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
        // The connection arrives late and is adopted by the pool.
        resolveLate(makeFakeConnection());
        await delay(20);
        expect(pool.connections.length).toBe(1);
        // Shutdown cleans up the late connection.
        await pool.close();
        expect(pool.connections.length).toBe(0);
    });

    test("acquisition timeout then LATE connection failure then shutdown", async () => {
        let rejectLate;
        const failFactory = (signal) => new Promise((resolve, reject) => {
            rejectLate = reject;
            signal?.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
        });
        const pool = new ApnsConnectionPool(failFactory, 1, {}, noopLogger, 0, 30);
        await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
        rejectLate(new Error("late dial failure"));
        await delay(20);
        // Shutdown completes despite the late failure.
        await pool.close();
        expect(pool.connections.length).toBe(0);
    });
});
