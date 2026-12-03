import { describe, expect, test } from "bun:test";
import { ApnsConnectionPool } from "../src/pool.js";
import { AcquireTimeoutError, OverloadError } from "../src/index.js";

const noopLogger = { debug() { }, warn() { }, info() { } };
// A factory that never completes holds the only capacity slot as a pending
// creation, so further acquisitions must queue (or be rejected). The pool is not
// closed in these tests (close would await the never-settling creation).
const neverFactory = () => new Promise(() => { });
const delay = (ms) => new Promise((r) => setTimeout(r, ms));

describe("JS acquisition bounds (hardening parity)", () => {
    test("a full bounded queue returns an explicit overload", async () => {
        const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 1, 0);
        const first = pool.acquire(); first.catch(() => { });
        const second = pool.acquire(); second.catch(() => { });
        await expect(pool.acquire()).rejects.toBeInstanceOf(OverloadError);
        let secondSettled = false;
        second.then(() => { secondSettled = true; }, () => { secondSettled = true; });
        await delay(30);
        expect(secondSettled).toBe(false);
    });

    test("an acquisition times out against the acquire deadline (cold dial)", async () => {
        const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 0, 50);
        await expect(pool.acquire()).rejects.toBeInstanceOf(AcquireTimeoutError);
    });

    test("a queued acquisition times out and frees its queue slot", async () => {
        const pool = new ApnsConnectionPool(neverFactory, 1, {}, noopLogger, 1, 50);
        const first = pool.acquire(); first.catch(() => { });
        const second = pool.acquire();
        await expect(second).rejects.toBeInstanceOf(AcquireTimeoutError);
        // Its slot freed: another acquisition can queue again rather than overload.
        let overloaded = false;
        const third = pool.acquire();
        third.catch((e) => { overloaded = e instanceof OverloadError; });
        await delay(20);
        expect(overloaded).toBe(false);
    });
});
