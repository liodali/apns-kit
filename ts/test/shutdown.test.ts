import { describe, expect, test } from "bun:test";
import { ApnsConnectionPool } from "../src/pool";
import type { ApnsConnection } from "../src/connection";
import { AcquireTimeoutError, PoolClosedError, type ApnsClientMetricsListener } from "../src";
import { noopLogger } from "../src/logger";

const delay = (ms: number) => new Promise((r) => setTimeout(r, ms));

// A factory that hangs until its abort signal fires (mirrors ApnsConnection.connect).
const hangingFactory = (signal: AbortSignal) =>
  new Promise<ApnsConnection>((_resolve, reject) => {
    if (signal.aborted) return reject(new PoolClosedError());
    signal.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
  });

// The pool reports adoption/removal through metrics; count them to observe the live
// connection set without reaching into private state.
const countingMetrics = () => {
  const counts = { added: 0, removed: 0 };
  const metrics: ApnsClientMetricsListener = {
    handleConnectionAdded: () => counts.added++,
    handleConnectionRemoved: () => counts.removed++,
  };
  return { counts, metrics, live: () => counts.added - counts.removed };
};

const makeFakeConnection = (): ApnsConnection => {
  let listener: (() => void) | undefined;
  return {
    isUsable: true,
    inFlight: 0,
    hasStreamCapacity: true,
    onCapacityReleased: undefined,
    onClose(l: () => void) {
      listener = l;
    },
    async close() {
      listener?.();
    },
  } as unknown as ApnsConnection;
};

describe("TS shutdown settlement and owned setup cleanup", () => {
  test("close settles waiting acquisitions promptly and aborts hanging setup", async () => {
    const pool = new ApnsConnectionPool(hangingFactory, 1, {}, noopLogger, 0, 0);
    const first = pool.acquire(); // pending creation that hangs
    first.catch(() => {});
    const second = pool.acquire(); // queued waiter
    const closing = pool.close();
    // The waiter must settle immediately, not block behind the hanging setup.
    await expect(second).rejects.toBeInstanceOf(PoolClosedError);
    // close must not hang on the never-settling factory (abort signal cleans it up).
    await closing;
    await expect(first).rejects.toBeInstanceOf(PoolClosedError);
  });

  test("acquisition timeout then LATE connection success then shutdown", async () => {
    let resolveLate!: (c: ApnsConnection) => void;
    const lateFactory = (signal: AbortSignal) =>
      new Promise<ApnsConnection>((resolve, reject) => {
        resolveLate = resolve;
        signal.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
      });
    const { metrics, live } = countingMetrics();
    const pool = new ApnsConnectionPool(lateFactory, 1, metrics, noopLogger, 0, 30);
    // The caller times out, but the creation stays pool-owned.
    await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
    // The connection arrives late and is adopted by the pool.
    resolveLate(makeFakeConnection());
    await delay(20);
    expect(live()).toBe(1);
    // Shutdown cleans up the late connection.
    await pool.close();
    expect(live()).toBe(0);
  });

  test("acquisition timeout then LATE connection failure then shutdown", async () => {
    let rejectLate!: (e: unknown) => void;
    const failFactory = (signal: AbortSignal) =>
      new Promise<ApnsConnection>((_resolve, reject) => {
        rejectLate = reject;
        signal.addEventListener("abort", () => reject(new PoolClosedError()), { once: true });
      });
    const { metrics, live } = countingMetrics();
    const pool = new ApnsConnectionPool(failFactory, 1, metrics, noopLogger, 0, 30);
    await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
    rejectLate(new Error("late dial failure"));
    await delay(20);
    // Shutdown completes despite the late failure.
    await pool.close();
    expect(live()).toBe(0);
  });
});