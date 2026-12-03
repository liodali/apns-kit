import { describe, expect, test } from "bun:test";
import net from "node:net";
import { ApnsConnection } from "../src/connection.js";
import { ApnsConnectionPool } from "../src/pool.js";
import { PoolClosedError } from "../src/index.js";

const noopLogger = { debug() { }, warn() { }, info() { } };
const delay = (ms) => new Promise((r) => setTimeout(r, ms));

describe("aborted setup opens no connection afterward", () => {
    test("deferred TLS options followed by abort do not create a socket", async () => {
        let resolveOverrides;
        let factoryCalls = 0;
        const controller = new AbortController();
        const connecting = ApnsConnection.connect({
            host: "localhost",
            port: 1,
            tls: {},
            // Resolves only after we abort, so the post-await cancellation check
            // must prevent any socket/session creation.
            tlsOverrides: () => new Promise((resolve) => { resolveOverrides = resolve; }),
            socketFactory: () => { factoryCalls++; return new net.Socket(); },
            signal: controller.signal,
        });
        connecting.catch(() => { });
        controller.abort();
        resolveOverrides({});
        await expect(connecting).rejects.toBeInstanceOf(PoolClosedError);
        await delay(20);
        expect(factoryCalls).toBe(0);
    });
});

describe("late connection cleanup is awaited by shutdown", () => {
    test("close waits for a late-created connection's cleanup barrier", async () => {
        let resolveFactory;
        let releaseCleanup;
        let cleanupDone = false;
        const cleanupBarrier = new Promise((resolve) => { releaseCleanup = resolve; });
        const fakeConnection = {
            isUsable: true,
            inFlight: 0,
            onClose() { },
            async close() { await cleanupBarrier; cleanupDone = true; },
        };
        // Resolves late even after abort (a setup that completes despite shutdown).
        const factory = () => new Promise((resolve) => { resolveFactory = resolve; });
        const pool = new ApnsConnectionPool(factory, 1, {}, noopLogger, 0, 0);
        const acquisition = pool.acquire();
        acquisition.catch(() => { });

        const closing = pool.close();
        let closeResolved = false;
        closing.then(() => { closeResolved = true; });

        // The connection arrives after close began; its cleanup is held behind a barrier.
        resolveFactory(fakeConnection);
        await delay(30);
        expect(cleanupDone).toBe(false);
        expect(closeResolved).toBe(false); // close must still be waiting on cleanup

        releaseCleanup();
        await closing;
        expect(cleanupDone).toBe(true);
        expect(closeResolved).toBe(true);
    });
});
