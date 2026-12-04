import { describe, expect, test } from "bun:test";
import { ApnsClient, RequestCancelledError, SimpleApnsPushNotification } from "../src/index.js";
import { DEVICE_TOKEN, fixture, signingKey, startServer, TOPIC } from "./helpers.js";

const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const notif = () => new SimpleApnsPushNotification(DEVICE_TOKEN, TOPIC, '{"aps":{"alert":"hi"}}');
const clientOpts = (port, extra = {}) => ({
    host: "localhost", port, signingKey, trustedServerCertificates: fixture("ca.pem"), ...extra,
});

// A mock whose responses stall until released, signalling each request's receipt.
async function stallServer() {
    const receiveWaiters = [];
    let resolveRelease;
    const release = new Promise((r) => { resolveRelease = r; });
    const nextReceived = () => new Promise((r) => receiveWaiters.push(r));
    const { server, port } = await startServer({
        rawResponder: (stream, headers) => {
            receiveWaiters.shift()?.();
            void release.then(() => {
                if (!stream.destroyed && !stream.closed) {
                    stream.respond({ ":status": 200, "apns-id": headers["apns-id"] ?? "id" }, { endStream: true });
                }
            });
        },
    });
    return { server, port, nextReceived, release: () => resolveRelease() };
}

describe("JS caller-driven cancellation", () => {
    test("an already-aborted signal fails before submission", async () => {
        const { server, port } = await startServer();
        const client = new ApnsClient(clientOpts(port));
        const controller = new AbortController();
        controller.abort();
        const err = await client.sendNotification(notif(), { signal: controller.signal }).catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(false);
        await client.close();
        await server.shutdown();
    });

    test("cancelling a submitted request resets the stream and reuses the connection", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const counts = { added: 0, removed: 0 };
        const client = new ApnsClient(clientOpts(port, {
            metricsListener: {
                handleConnectionAdded: () => counts.added++,
                handleConnectionRemoved: () => counts.removed++,
            },
        }));
        const controller = new AbortController();
        const recv = nextReceived();
        const pending = client.sendNotification(notif(), { signal: controller.signal });
        pending.catch(() => { });
        await recv; // submitted
        controller.abort();
        const err = await pending.catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(true);
        release();
        // The same connection survives the single-stream reset.
        expect((await client.sendNotification(notif())).accepted).toBe(true);
        expect(counts.added).toBe(1);
        expect(counts.removed).toBe(0);
        await client.close();
        await server.shutdown();
    });

    test("cancelling a queued acquisition (stream cap full) is not delivery-unknown", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const client = new ApnsClient(clientOpts(port, { maxConcurrentStreams: 1 }));
        const recv = nextReceived();
        const first = client.sendNotification(notif());
        first.catch(() => { });
        await recv; // first holds the only stream slot
        const controller = new AbortController();
        const second = client.sendNotification(notif(), { signal: controller.signal });
        second.catch(() => { });
        await delay(30); // second queues (connection saturated)
        controller.abort();
        const err = await second.catch((e) => e);
        expect(err).toBeInstanceOf(RequestCancelledError);
        expect(err.deliveryUnknown).toBe(false);
        release();
        expect((await first).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });
});

describe("JS client-side stream admission cap", () => {
    test("a saturated connection spills to a second connection", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const counts = { added: 0 };
        const client = new ApnsClient(clientOpts(port, {
            concurrentConnections: 2,
            maxConcurrentStreams: 1,
            metricsListener: { handleConnectionAdded: () => counts.added++ },
        }));
        const r1 = nextReceived();
        const f1 = client.sendNotification(notif());
        f1.catch(() => { });
        await r1; // conn1 saturated
        const r2 = nextReceived();
        const f2 = client.sendNotification(notif());
        f2.catch(() => { });
        await r2; // conn2 used
        expect(counts.added).toBe(2);
        release();
        expect((await f1).accepted).toBe(true);
        expect((await f2).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });

    test("with one connection at the cap, the next request waits then succeeds", async () => {
        const { server, port, nextReceived, release } = await stallServer();
        const client = new ApnsClient(clientOpts(port, { concurrentConnections: 1, maxConcurrentStreams: 1 }));
        const r1 = nextReceived();
        const f1 = client.sendNotification(notif());
        f1.catch(() => { });
        await r1;
        let secondSettled = false;
        const f2 = client.sendNotification(notif());
        f2.then(() => { secondSettled = true; }, () => { secondSettled = true; });
        await delay(40);
        expect(secondSettled).toBe(false); // waits for capacity
        release();
        expect((await f1).accepted).toBe(true);
        expect((await f2).accepted).toBe(true);
        await client.close();
        await server.shutdown();
    });
});
